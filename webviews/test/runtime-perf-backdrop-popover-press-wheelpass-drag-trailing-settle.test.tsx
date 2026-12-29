import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const scope = globalThis as Record<string, unknown>;

type TimerEntry = { id: number; callback: () => void; dueAt: number; delayMs: number };

function installFakeTimers(win: Window) {
  let now = 30_000;
  let nextId = 1;
  const entries = new Map<number, TimerEntry>();
  const origDateNow = Date.now;
  const origGlobalSet = globalThis.setTimeout;
  const origGlobalClear = globalThis.clearTimeout;
  const origWinSet = win.setTimeout;
  const origWinClear = win.clearTimeout;

  const fakeSet = ((cb: () => void, ms = 0) => {
    const id = nextId++;
    const delayMs = Math.max(0, ms);
    entries.set(id, { id, callback: cb, dueAt: now + delayMs, delayMs });
    return id as unknown as ReturnType<typeof setTimeout>;
  }) as typeof setTimeout;
  const fakeClear = ((id: ReturnType<typeof setTimeout> | undefined) => {
    if (id !== undefined) entries.delete(id as unknown as number);
  }) as typeof clearTimeout;

  Date.now = () => now;
  globalThis.setTimeout = fakeSet;
  globalThis.clearTimeout = fakeClear;
  win.setTimeout = fakeSet as unknown as typeof win.setTimeout;
  win.clearTimeout = fakeClear as unknown as typeof win.clearTimeout;

  return {
    active: () => entries.size,
    advance(ms: number) {
      const target = now + ms;
      while (true) {
        let earliest: TimerEntry | undefined;
        for (const entry of entries.values()) {
          if (entry.dueAt <= target && (!earliest || entry.dueAt < earliest.dueAt)) earliest = entry;
        }
        if (!earliest) break;
        now = earliest.dueAt;
        entries.delete(earliest.id);
        earliest.callback();
      }
      now = target;
    },
    fireEarliestEarly(elapsedMs: number) {
      let earliest: TimerEntry | undefined;
      for (const entry of entries.values()) {
        if (!earliest || entry.dueAt < earliest.dueAt) earliest = entry;
      }
      if (!earliest) return false;
      now += elapsedMs;
      entries.delete(earliest.id);
      earliest.callback();
      return true;
    },
    restore() {
      Date.now = origDateNow;
      globalThis.setTimeout = origGlobalSet;
      globalThis.clearTimeout = origGlobalClear;
      win.setTimeout = origWinSet;
      win.clearTimeout = origWinClear;
      entries.clear();
    },
  };
}

function setupDom() {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  let hidden = false;
  Object.defineProperty(win.document, "hidden", {
    configurable: true,
    get: () => hidden,
  });
  Object.defineProperty(win.document, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  Object.defineProperty(win, "matchMedia", {
    configurable: true,
    value: () => ({
      matches: false,
      media: "",
      addEventListener() {},
      removeEventListener() {},
      addListener() {},
      removeListener() {},
    }),
  });
  const pendingRafs = new Set<number>();
  let rafId = 1;
  const fakeRaf = (cb: FrameRequestCallback) => {
    const id = rafId++;
    pendingRafs.add(id);
    void Promise.resolve().then(() => {
      if (pendingRafs.delete(id)) cb(0);
    });
    return id;
  };
  const fakeCancelRaf = (id: number) => {
    pendingRafs.delete(id);
  };
  win.requestAnimationFrame = fakeRaf;
  win.cancelAnimationFrame = fakeCancelRaf;

  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    PointerEvent: win.MouseEvent,
    WheelEvent: win.WheelEvent,
    customElements: win.customElements,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: fakeRaf,
    cancelAnimationFrame: fakeCancelRaf,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as [string, boolean, unknown]);
  Object.assign(scope, replacements);

  const setHidden = (next: boolean) => {
    hidden = next;
    win.document.dispatchEvent(new win.Event("visibilitychange"));
  };
  return { dom, saved, setHidden };
}

describe("Wave 4U parked-tab hibernation", () => {
  test("installSolidBackdrop detaches theme/media listeners while hidden and updates on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { installSolidBackdrop, parseComputedColor } = await importWithDom(() => import("../src/backdrop"));
      expect(parseComputedColor("rgba(10, 20, 30, 0.5)")).toEqual({ r: 10, g: 20, b: 30, a: 0.5 });
      expect(parseComputedColor("color(srgb 1 0.5 0 / 50%)")).toEqual({ r: 255, g: 127.5, b: 0, a: 0.5 });

      let computedCalls = 0;
      const origGetComputed = scope.getComputedStyle as typeof getComputedStyle;
      scope.getComputedStyle = ((el: Element) => {
        computedCalls += 1;
        return origGetComputed(el);
      }) as typeof getComputedStyle;

      installSolidBackdrop(dom.window as unknown as Window);
      const afterBoot = computedCalls;
      expect(afterBoot).toBeGreaterThan(0);

      // Hidden: cmux-theme events do not trigger backdrop recomputation.
      setHidden(true);
      dom.window.dispatchEvent(new dom.window.Event("cmux-theme"));
      expect(computedCalls).toBe(afterBoot);

      // Reveal: listeners re-attach and backdrop updates immediately.
      setHidden(false);
      expect(computedCalls).toBeGreaterThan(afterBoot);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("usePopoverTrigger clears active press marker and listeners when page hides mid-press", async () => {
    const { dom, saved, setHidden } = setupDom();
    let root: Root | null = null;
    try {
      const { usePopoverTrigger } = await importWithDom(() => import("../src/ui/popoverTrigger"));
      root = createRoot(dom.window.document.getElementById("root")!);
      let isOpen = false;
      function Harness() {
        const props = usePopoverTrigger(isOpen, (next) => {
          isOpen = next;
        });
        return createElement("button", { type: "button", id: "trig", ...props }, "Open");
      }
      await act(async () => {
        root!.render(createElement(Harness));
      });
      const btn = dom.window.document.getElementById("trig")!;
      await act(async () => {
        const down = new dom.window.MouseEvent("pointerdown", { bubbles: true, button: 0 });
        Object.defineProperty(down, "pointerType", { value: "mouse" });
        Object.defineProperty(down, "pointerId", { value: 1 });
        btn.dispatchEvent(down);
      });
      expect(btn.dataset.pressActive).toBe("true");

      // Hide page mid-press: pressActive marker clears immediately.
      await act(async () => {
        setHidden(true);
      });
      expect(btn.dataset.pressActive).toBeUndefined();
    } finally {
      if (root) {
        await act(async () => {
          root!.unmount();
        });
      }
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("pressRelease watchPress and trackHeldMenuRelease end cleanly when page hides", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { watchPress, trackHeldMenuRelease } = await importWithDom(() => import("../src/ui/pressRelease"));
      const ends: string[] = [];
      const stopWatch = watchPress(dom.window.document, {
        end: (how) => ends.push(how),
      });
      let menuClosed = 0;
      const stopMenu = trackHeldMenuRelease(
        dom.window.document,
        { clientX: 0, clientY: 0 },
        () => null,
        () => {
          menuClosed += 1;
        },
      );
      try {
        setHidden(true);
        expect(ends).toEqual(["blur"]);
        // Re-hiding does not re-trigger after immediate unsubscribe.
        setHidden(false);
        setHidden(true);
        expect(ends).toEqual(["blur"]);
        expect(menuClosed).toBe(0);
      } finally {
        stopWatch();
        stopMenu();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("wheelPassThrough and installDockWheelHold detach wheel listeners while hidden and re-attach on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { installWheelPassThrough, installDockWheelHold } = await importWithDom(
        () => import("../src/agent-session/acpmux/wheelPassThrough"),
      );
      const doc = dom.window.document;
      const main = doc.createElement("div");
      const scroller = doc.createElement("div");
      const jump = doc.createElement("button");
      jump.className = "acpmux-jump-latest";
      const dock = doc.createElement("div");
      const card = doc.createElement("div");
      dock.append(card);
      main.append(scroller, jump, dock);
      doc.body.append(main);

      const deltas: number[] = [];
      const stopPass = installWheelPassThrough(scroller, main, (d) => deltas.push(d));
      const stopHold = installDockWheelHold(dock);
      try {
        // Hidden: both listeners are detached.
        setHidden(true);
        jump.dispatchEvent(new dom.window.WheelEvent("wheel", { bubbles: true, cancelable: true, deltaY: 30 }));
        expect(deltas).toEqual([]);
        const hiddenHold = new dom.window.WheelEvent("wheel", { bubbles: true, cancelable: true, deltaY: 30 });
        card.dispatchEvent(hiddenHold);
        expect(hiddenHold.defaultPrevented).toBe(false);

        // Reveal: both listeners re-attach.
        setHidden(false);
        jump.dispatchEvent(new dom.window.WheelEvent("wheel", { bubbles: true, cancelable: true, deltaY: 30 }));
        expect(deltas).toEqual([30]);
        const visibleHold = new dom.window.WheelEvent("wheel", { bubbles: true, cancelable: true, deltaY: 30 });
        card.dispatchEvent(visibleHold);
        expect(visibleHold.defaultPrevented).toBe(true);
      } finally {
        stopPass();
        stopHold();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("updatedCardDrag pressCard cancels active drag and detaches window listeners when page hides", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { pressCard } = await importWithDom(() => import("../src/pages/changelog/updatedCardDrag"));
      const card = dom.window.document.createElement("div");
      dom.window.document.body.append(card);
      const drops: string[] = [];
      const host = {
        place: () => ({ anchor: "bottom" as const, above: 200, below: 0 }),
        move: () => {},
        drop: (row: string) => drops.push(row),
        dismiss: () => {},
      };
      const down = new dom.window.MouseEvent("pointerdown", { bubbles: true, button: 0, clientX: 10, clientY: 10 });
      Object.defineProperty(down, "pointerId", { value: 3 });
      Object.defineProperty(down, "screenX", { value: 10 });
      Object.defineProperty(down, "screenY", { value: 10 });
      pressCard(card, down as unknown as PointerEvent, host, "spring", () => {});

      const move = new dom.window.MouseEvent("pointermove", { bubbles: true, buttons: 1, clientX: 10, clientY: 40 });
      Object.defineProperty(move, "pointerId", { value: 3 });
      Object.defineProperty(move, "screenX", { value: 10 });
      Object.defineProperty(move, "screenY", { value: 40 });
      dom.window.dispatchEvent(move);
      expect(card.dataset.dragging).toBe("");

      // Hide page mid-drag: cancels drag cleanly and drops back at anchor.
      setHidden(true);
      expect(card.dataset.dragging).toBeUndefined();
      expect(drops).toEqual(["bottom"]);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("inputPending detaches recent-input capture listeners while hidden and re-attaches on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { inputPending, listenForInput } = await importWithDom(
        () => import("../src/agent-session/acpmux/inputPending"),
      );
      listenForInput();
      dom.window.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "a" }));
      expect(inputPending()).toBe(true);

      // Hide detaches listeners and resets lastInputAt.
      setHidden(true);
      expect(inputPending()).toBe(false);
      dom.window.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "b" }));
      expect(inputPending()).toBe(false);

      // Reveal re-attaches listeners.
      setHidden(false);
      dom.window.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "c" }));
      expect(inputPending()).toBe(true);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("trailingTimer hibernates pending timer while hidden, guards early wake, and resumes remaining delay", async () => {
    const { dom, saved, setHidden } = setupDom();
    let timers: ReturnType<typeof installFakeTimers> | null = null;
    try {
      const { trailingTimer } = await importWithDom(() => import("../src/ui/trailingTimer"));
      timers = installFakeTimers(dom.window as unknown as Window);
      let fires = 0;
      const t = trailingTimer(() => {
        fires += 1;
      });
      try {
        t.push(200);
        expect(t.pending).toBe(true);
        expect(timers.active()).toBe(1);

        // Early wake at +50ms re-arms instead of firing.
        expect(timers.fireEarliestEarly(50)).toBe(true);
        expect(fires).toBe(0);
        expect(timers.active()).toBe(1);

        // Hide page: 0 active timers while parked, still pending.
        setHidden(true);
        expect(timers.active()).toBe(0);
        expect(t.pending).toBe(true);
        timers.advance(50);
        expect(fires).toBe(0);

        // Reveal: remaining 100ms arms and fires cleanly.
        setHidden(false);
        expect(timers.active()).toBe(1);
        timers.advance(99);
        expect(fires).toBe(0);
        timers.advance(1);
        expect(fires).toBe(1);
        expect(t.pending).toBe(false);
        expect(timers.active()).toBe(0);
      } finally {
        t.stop();
      }
    } finally {
      timers?.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("paneSettle holdSettle hibernates timeout while hidden, guards early wake, and flushes on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    let timers: ReturnType<typeof installFakeTimers> | null = null;
    try {
      const { holdSettle, releaseSettle, whenSettled } = await importWithDom(
        () => import("../src/agent-session/acpmux/paneSettle"),
      );
      timers = installFakeTimers(dom.window as unknown as Window);
      const owner = {};
      let flushed = 0;
      try {
        holdSettle(owner);
        whenSettled("k1", () => {
          flushed += 1;
        });
        expect(timers.active()).toBe(1);
        expect(flushed).toBe(0);

        // Early wake at +100ms re-arms for remaining 300ms.
        expect(timers.fireEarliestEarly(100)).toBe(true);
        expect(flushed).toBe(0);
        expect(timers.active()).toBe(1);

        // Hide page: timer drops to 0.
        setHidden(true);
        expect(timers.active()).toBe(0);
        timers.advance(100);
        expect(flushed).toBe(0);

        // Reveal: remaining 200ms fires and releases queued notifications.
        setHidden(false);
        expect(timers.active()).toBe(1);
        timers.advance(200);
        expect(flushed).toBe(1);
        expect(timers.active()).toBe(0);
      } finally {
        releaseSettle(owner);
      }
    } finally {
      timers?.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);
});

describe("Wave 4U hot-path allocation & ??= equivalence", () => {
  test("sameJson compares arrays, toJSON objects, and omitted keys without ??=", async () => {
    const { sameJson, sameJsonObjectsWithoutKey } = await import("../src/sameJson");
    const d1 = new Date("2026-01-01T00:00:00Z");
    const d2 = "2026-01-01T00:00:00.000Z";
    expect(sameJson([d1, { a: 1, b: undefined }], [d2, { a: 1 }])).toBe(true);
    expect(sameJson({ toOmit: { toJSON: () => undefined }, x: 1 }, { x: 1 })).toBe(true);
    expect(sameJsonObjectsWithoutKey({ a: 1, skip: 1 }, { a: 1, skip: 2 }, "skip")).toBe(true);
  });

  test("streamedOutputs lazily allocates cutContent and thins superseded updates", async () => {
    const { cutAfter, thinStreamedOutputs } = await import("../src/agent-session/acpmux/direct/streamedOutputs");
    const events = [
      {
        seq: 1,
        dir: "in",
        kind: "tool_call",
        msg: {
          method: "session/update",
          params: {
            update: { toolCallId: "t1", content: [{ type: "content", content: { type: "text", text: "a" } }] },
          },
        },
      },
      {
        seq: 2,
        dir: "in",
        kind: "tool_call_update",
        msg: {
          method: "session/update",
          params: {
            update: { toolCallId: "t1", content: [{ type: "content", content: { type: "text", text: "ab" } }] },
          },
        },
      },
      {
        seq: 3,
        dir: "in",
        kind: "tool_call_update",
        msg: {
          method: "session/update",
          params: {
            update: { toolCallId: "t1", content: [{ type: "content", content: { type: "text", text: "abc" } }] },
          },
        },
      },
    ] as never;
    const thinned = thinStreamedOutputs(events);
    expect(thinned).not.toBe(events);
    expect(thinned[1]?.msg.params.update.content).toBeUndefined();
    expect(cutAfter(thinned, 10)).toHaveLength(3);
    const restored = cutAfter(thinned, 2);
    expect(restored).toHaveLength(2);
    expect(restored[1]?.msg.params.update.content).toEqual([
      { type: "content", content: { type: "text", text: "abc" } },
    ]);
  });

  test("agentText detects headers and rejects non-name leading words without split regex", async () => {
    const { agentText } = await import("../src/agent-session/acpmux/agentText");
    expect(agentText("From Codex:\nReady to ship.")).toEqual({ from: "Codex", signals: ["header"] });
    expect(agentText("From now on:\nDo this.")).toEqual({ signals: [] });
  });

  test("keptLayouts seeds RowHeight entries without conditional spread allocations", async () => {
    const { KeptLayouts } = await import("../src/agent-session/acpmux/conversation/keptLayouts");
    let clock = 100;
    const layouts = new KeptLayouts<string>(4, () => clock);
    const row1 = { id: "r1", version: 1, text: "hello" };
    const heights = new WeakMap<typeof row1, { width: number; height: number; edge?: string; scale?: number }>();
    heights.set(row1, { width: 400, height: 80, edge: "top", scale: 1 });
    layouts.record("s1", { drawn: "d1", rows: [row1], heights, look: "L", view: "V", registry: "R" });
    expect(layouts.show("s1", "L", "V", "R", 1)).toBe("d1");
    const row1Copy = { id: "r1", version: 1, text: "hello" };
    const into = new WeakMap<typeof row1Copy, { width: number; height: number; edge?: string; scale?: number }>();
    layouts.seed("s1", [row1Copy], into, 1);
    expect(into.get(row1Copy)).toEqual({ width: 400, height: 80, edge: "top", scale: 1 });
    clock += 10;
  });

  test("promptSuggestion selects newest qualifying PR in a single pass and strips folder slashes", async () => {
    const { folder, promptSuggestion } = await import("../src/agent-session/acpmux/promptSuggestion");
    expect(folder("/repo/app///")).toBe("/repo/app");
    expect(folder("///")).toBeUndefined();
    const now = 10_000_000;
    const suggestion = promptSuggestion(
      [
        {
          sessionId: "s-old",
          cwd: "/repo/app/",
          updatedAt: now - 5000,
          pullRequest: { number: 10, title: "Old PR", state: "open", checks: "passing" },
        } as never,
        {
          sessionId: "s-new",
          cwd: "/repo/app",
          updatedAt: now - 1000,
          pullRequest: { number: 11, title: "New PR", state: "draft", checks: "none" },
        } as never,
      ],
      { sessionId: "me", cwd: "/repo/app" },
      now,
    );
    expect(suggestion).toEqual({ kind: "draft", number: 11, title: "New PR" });
  });

  test("createDocumentPump processes batches cleanly without ??=", async () => {
    const { createDocumentPump } = await import("../src/agent-session/acpmux/documentPump");
    const committed: number[] = [];
    const pump = createDocumentPump<{ changes?: number[] }, number, string, number[]>({
      frameKey: "w4u-test",
      globalKey: "__cmuxW4uPumpTest",
      parse: (v) => (typeof v === "number" ? v : null),
      makePart: () => [],
      route: (change, hosts, parts) => {
        for (const h of hosts) {
          let part = parts.get(h);
          if (!part) {
            part = [];
            parts.set(h, part);
          }
          part.push(change);
        }
      },
      commit: (_h, part) => committed.push(...part),
      take: () => {},
    });
    const syncLanes = {
      frame: (_key: string, fn: (slice: { shouldYield: () => boolean }) => void) => {
        fn({ shouldYield: () => false });
      },
      inputPending: () => false,
      yield: () => Promise.resolve(),
    };
    try {
      pump.listen(syncLanes as never);
      pump.add("host-1", () => Promise.resolve());
      pump.receive({ changes: [1, 2, 3] }, syncLanes as never);
      pump.receive({}, syncLanes as never);
      expect(committed).toEqual([1, 2, 3]);
    } finally {
      pump.reset();
    }
  });
});
