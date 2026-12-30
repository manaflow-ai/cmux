import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { computerUseTitle } from "../src/agent-session/acpmux/conversation/computerUseCalls";
import { cronWords, nextCronFire } from "../src/agent-session/acpmux/session-info/cronWords";
import { createOverlay } from "../src/agent-session/acpmux/uiPointer/overlay";
import { SceneMount } from "../src/apps/scene/panels";
import { mountChromePage } from "../src/browser-chrome/page-info/mountChromePage";
import {
  keybindingEntries,
  keybindingRules,
  parseChord,
  parseKeySequence,
  type MonacoKeyApi,
} from "../src/pages/editor/vscodeKeys";
import {
  isPlacementMap,
  parsePlacement,
  placement,
  placementKey,
  placementRect,
  placementsValue,
  placementText,
  readPlacements,
} from "../src/pages/settings/backgroundPlacement";
import { parseLimitUsd, parseShapeKey, spendingModel } from "../src/pages/settings/spending";
import { SETUP_OPS } from "../src/pages/setup-card/ops";
import { SetupCardPage } from "../src/pages/setup-card/SetupCardPage";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { clockSizer, clockSizerAcrossUnits, signed } from "../src/ui/Typography";

const flushObservers = () => new Promise<void>((resolve) => setImmediate(resolve));

describe("PR #2au parked-tab overlay, chromePage, SceneMount, SetupCardPage deferral", () => {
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

  test("uiPointer createOverlay cancels queued redraw rAF on hide, suppresses parked mutations, and catches up on reveal", async () => {
    const doc = dom.window.document;
    const target = doc.createElement("button");
    target.textContent = "Run";
    let targetWidth = 80;
    target.getBoundingClientRect = () => ({ x: 10, y: 20, width: targetWidth, height: 30 }) as DOMRect;
    doc.body.append(target);

    const overlay = createOverlay(doc, { density: "compact", placement: "above" });
    overlay.show(target, { x: 15, y: 25 });
    // First resize is ignored (initial report), second triggers changed() -> queues 1 rAF.
    fireResize(target);
    targetWidth = 120;
    fireResize(target);
    expect(queuedFrames.size).toBe(1);

    // Park before the rAF runs: queued frame must be cancelled.
    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    expect(queuedFrames.size).toBe(0);
    expect(cancelledIds.length).toBe(1);

    // Further resize events while parked schedule no frames.
    targetWidth = 160;
    fireResize(target);
    expect(queuedFrames.size).toBe(0);

    // Reveal catches up and redraws the outline with the latest width.
    doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(queuedFrames.size).toBe(1);
    runQueuedFrames();
    const outline = overlay.host.querySelector(".cmux-ui-pointer-outline") as HTMLElement;
    expect(outline.style.width).toBe("160px");

    overlay.remove();
  });

  test("mountChromePage defers parked ResizeObserver size reports and catches up on reveal", async () => {
    const doc = dom.window.document;
    const host = doc.createElement("div");
    let height = 220;
    host.getBoundingClientRect = () => ({ height }) as DOMRect;
    doc.body.append(host);

    const calls: Array<{ op: string; params: unknown }> = [];
    let pushState: ((s: { revision: number }) => void) | undefined;
    const client = {
      subscribe: async (_topic: string, handler: (s: { revision: number }) => void) => {
        pushState = handler;
        return () => {};
      },
      call: async (op: string, params: unknown) => {
        calls.push({ op, params });
        return null;
      },
      on: () => () => {},
    };

    let unmount!: () => void;
    await act(async () => {
      unmount = mountChromePage(host, client as never, {
        page: "page-info",
        render: (s: { revision: number }) => <div>rev {s.revision}</div>,
      });
    });
    await act(async () => {
      pushState?.({ revision: 1 });
    });
    expect(calls.length).toBe(1);

    // Park tab and trigger resize: must not send size IPC while parked.
    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    height = 310;
    fireResize(host);
    expect(calls.length).toBe(1);

    // Reveal catches up once with the updated height.
    doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(calls.length).toBe(2);
    expect(calls[1]!.params).toEqual({ height: 310, revision: 1 });

    await act(async () => {
      unmount();
    });
  });

  test("SceneMount defers parked ResizeObserver layout reports and catches up on reveal", async () => {
    const doc = dom.window.document;
    const host = doc.createElement("div");
    doc.body.append(host);

    const heights: number[] = [];
    const disconnectedStatus = { state: "disconnected" as const };
    const mounted = {
      panel: { app_id: "demo", panel_id: "p1", title: "Demo" },
      store: {
        subscribeStatus: () => () => {},
        getStatus: () => disconnectedStatus,
      },
      dispatch: () => {},
      reload: () => {},
      layout: (h: number) => heights.push(h),
      resolveAsset: () => undefined,
    };

    const root = createRoot(host);
    await act(async () => {
      root.render(<SceneMount mounted={mounted as never} />);
    });
    const box = host.querySelector(".cmux-app-scene-mount") as HTMLElement;
    let currentHeight = 140;
    box.getBoundingClientRect = () => ({ height: currentHeight }) as DOMRect;
    const afterMount = heights.length;

    // Park tab and trigger resize: must not call layout while parked.
    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    currentHeight = 260;
    fireResize(box);
    expect(heights.length).toBe(afterMount);

    // Reveal catches up with the latest height.
    doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(heights[heights.length - 1]).toBe(260);

    await act(async () => {
      root.unmount();
    });
  });

  test("SetupCardPage defers parked ResizeObserver size sends and catches up on reveal", async () => {
    const doc = dom.window.document;
    const host = doc.createElement("div");
    doc.body.append(host);

    const sent: Array<{ op: string; params: unknown }> = [];
    const store = {
      subscribe: () => () => {},
      getSnapshot: () => null,
      send: (op: string, params: unknown) => sent.push({ op, params }),
    };

    const root = createRoot(host);
    await act(async () => {
      root.render(<SetupCardPage store={store as never} />);
    });
    const frame = host.querySelector(".setup-card-frame") as HTMLElement;
    let h = 100;
    frame.getBoundingClientRect = () => ({ height: h }) as DOMRect;
    const countBeforePark = sent.length;

    // Park tab and resize: must not report size while parked.
    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    h = 240;
    fireResize(frame);
    expect(sent.length).toBe(countBeforePark);

    // Reveal catches up with SETUP_OPS.size.
    doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(sent.length).toBe(countBeforePark + 1);
    expect(sent[sent.length - 1]).toEqual({ op: SETUP_OPS.size, params: { height: 240 } });

    await act(async () => {
      root.unmount();
    });
  });
});

describe("PR #2au hoisted regex & zero-alloc hot-path helpers", () => {
  test("backgroundPlacement parsePlacement, placementText, placementRect, placementKey, and map helpers", () => {
    const p = parsePlacement("  fit 0.25 0.75 2  ");
    expect(p).toEqual({ mode: "fit", x: 0.25, y: 0.75, zoom: 2 });
    expect(placementText(p!)).toBe("fit 0.25 0.75 2");
    expect(placementText(placement("fill", 0.5, 0.5, 1))).toBe("fill");
    expect(placementRect(p!, { width: 1000, height: 500 }, { width: 500, height: 500 })).toEqual({
      x: -125,
      y: 0,
      width: 1000,
      height: 500,
    });
    expect(placementRect(p!, { width: 0, height: 500 }, { width: 500, height: 500 })).toBeNull();
    expect(placementKey("system:/Library/Wall.heic|frame:12|dark")).toBe("system:/Library/Wall.heic");
    expect(placementKey("none")).toBeNull();
    expect(readPlacements({ a: "fit 0.2 0.8", bad: "invalid" })).toEqual({
      a: { mode: "fit", x: 0.2, y: 0.8, zoom: 1 },
    });
    expect(placementsValue({ a: "fit 0.2 0.8" }, "a", placement("fill", 0.5, 0.5, 1))).toBeNull();
    expect(isPlacementMap({ a: "fill", b: "center 0.1 0.2 1.5" })).toBe(true);
    expect(isPlacementMap({ a: "bogus" })).toBe(false);
  });

  test("cronWords and nextCronFire preserve range/step parsing", () => {
    const t = (key: string, vals?: Record<string, string | number>) => `${key}:${JSON.stringify(vals ?? {})}`;
    expect(cronWords("*/5 * * * *", t)).toBe('cron.everyMinutes:{"n":5}');
    expect(cronWords("17 * * * *", t)).toBe('cron.hourly:{"minute":"17"}');
    const base = new Date(2026, 4, 10, 8, 10, 0).getTime();
    const next = nextCronFire("15-45/15 8-10 * * *", base);
    expect(next).toBe(new Date(2026, 4, 10, 8, 15, 0).getTime());
    expect(nextCronFire("bad cron", base)).toBeUndefined();
  });

  test("vscodeKeys parseChord, parseKeySequence, keybindingEntries, and keybindingRules", () => {
    const api: MonacoKeyApi = {
      KeyMod: { CtrlCmd: 2048, Shift: 1024, Alt: 512, WinCtrl: 256, chord: (a, b) => a * 10000 + b },
      KeyCode: { KeyK: 41, KeyL: 42, Digit0: 21, F12: 70, Minus: 83 },
    };
    expect(parseChord("cmd+shift+l", api)).toBe(2048 | 1024 | 42);
    expect(parseChord("cmd+-", api)).toBe(2048 | 83);
    expect(parseChord("f12", api)).toBe(70);
    expect(parseKeySequence("cmd+k cmd+0", api)).toBe((2048 | 41) * 10000 + (2048 | 21));
    expect(parseKeySequence("   ", api)).toBeNull();
    const entries = keybindingEntries([
      { key: "cmd+shift+l", command: "editor.action.format", when: "editorTextFocus" },
      { key: "bad", command: "123invalid" },
    ]);
    expect(entries.length).toBe(1);
    expect(keybindingRules(entries, api)).toEqual([
      { keybinding: 2048 | 1024 | 42, command: "editor.action.format", when: "editorTextFocus" },
    ]);
  });

  test("spending parseShapeKey, parseLimitUsd, and spendingModel", () => {
    expect(parseShapeKey("8x16")).toEqual({ vcpu: 8, memory_gib: 16 });
    expect(parseShapeKey("0x16")).toBeUndefined();
    expect(parseLimitUsd("$ 1,250.50")).toEqual({ ok: true, usd: 1250.5 });
    expect(parseLimitUsd("")).toEqual({ ok: true, usd: null });
    expect(parseLimitUsd("-5").ok).toBe(false);
    const model = spendingModel({ overage_limit_usd: 50, ask_above: { vcpu: 12, memory_gib: 24 } }, null, "en");
    expect(model.askAbove).toBe("12x24");
    expect(model.askOptions.some((o) => o.value === "12x24")).toBe(true);
  });

  test("computerUseCalls computerUseTitle handles shared vs differing targets without Set/spread churn", () => {
    const t = (key: string, vals?: Record<string, string | number>) => `${key}:${vals?.tool ?? vals?.server ?? ""}`;
    const tool = { name: "cu_click", state: "done" as const } as never;
    const same = computerUseTitle(
      t as never,
      [
        { server: "cmux-computer-use", tool: "cu_get_ui_tree", args: { app: "Chrome" } },
        { server: "cmux-computer-use", tool: "cu_get_ui_tree", args: { app: "Chrome" } },
      ],
      [tool, tool],
    );
    expect(same).toContain("get UI tree Chrome ×2");

    const diff = computerUseTitle(
      t as never,
      [
        { server: "cmux-computer-use", tool: "cu_click", args: { app: "Chrome" } },
        { server: "cmux-computer-use", tool: "cu_click", args: { app: "Safari" } },
      ],
      [tool, tool],
    );
    expect(diff).toContain("click ×2");
    expect(diff).not.toContain("Chrome");
  });

  test("Typography signed, clockSizer, and clockSizerAcrossUnits", () => {
    expect(signed("plain text")).toBe("plain text");
    expect(Array.isArray(signed("+3 more"))).toBe(true);
    expect(clockSizer("5m 4s")).toBe("00m 00s");
    expect(clockSizer("123h 4m")).toBe("000h 00m 00s");
    expect(clockSizer("42s")).toBe("00s");
    expect(clockSizerAcrossUnits("42s")).toBe("00m 00s");
    expect(clockSizer("   ")).toBe("   ");
  });
});
