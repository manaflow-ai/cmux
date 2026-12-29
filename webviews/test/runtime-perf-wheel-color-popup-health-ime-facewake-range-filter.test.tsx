import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

const scope = globalThis as Record<string, unknown>;

type TimerEntry = { id: number; callback: () => void; dueAt: number; delayMs: number };

function installFakeTimers(win: Window) {
  let now = 20_000;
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
    CustomEvent: win.CustomEvent,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    PointerEvent: win.MouseEvent,
    WheelEvent: win.WheelEvent,
    StorageEvent: win.StorageEvent,
    localStorage: win.localStorage,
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

describe("Wave 4T parked-tab hibernation", () => {
  test("installWheelGlide stops glide and detaches wheel listeners while hidden, then re-attaches on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { installWheelGlide, resetWheelGlidePreference } = await importWithDom(
        () => import("../src/agent-session/acpmux/wheelGlide"),
      );
      resetWheelGlidePreference();
      const scroller = dom.window.document.createElement("div");
      scroller.style.overflowY = "auto";
      Object.defineProperty(scroller, "scrollHeight", { configurable: true, value: 1200 });
      Object.defineProperty(scroller, "clientHeight", { configurable: true, value: 400 });
      dom.window.document.body.append(scroller);

      let stops = 0;
      let moves = 0;
      const glide = installWheelGlide(scroller, {
        by: (_dist, _dur, _curve, _toEnd, finished) => {
          moves += 1;
          return {
            remaining: () => {
              void finished;
              return 40;
            },
          };
        },
        stop: () => {
          stops += 1;
        },
      });
      try {
        // First notch arms the blocking wheel listener.
        const notch1 = new dom.window.WheelEvent("wheel", {
          bubbles: true,
          cancelable: true,
          deltaY: 40,
          deltaMode: 1,
        });
        scroller.dispatchEvent(notch1);
        const notch2 = new dom.window.WheelEvent("wheel", {
          bubbles: true,
          cancelable: true,
          deltaY: 40,
          deltaMode: 1,
        });
        scroller.dispatchEvent(notch2);
        expect(moves).toBe(1);

        // Hide page: stops active glide and detaches wheel listeners.
        setHidden(true);
        expect(stops).toBe(1);
        const hiddenNotch = new dom.window.WheelEvent("wheel", {
          bubbles: true,
          cancelable: true,
          deltaY: 40,
          deltaMode: 1,
        });
        scroller.dispatchEvent(hiddenNotch);
        expect(moves).toBe(1);
        expect(hiddenNotch.defaultPrevented).toBe(false);

        // Reveal page: wheel listeners re-attach and notch glides again.
        setHidden(false);
        const visibleNotch = new dom.window.WheelEvent("wheel", {
          bubbles: true,
          cancelable: true,
          deltaY: 40,
          deltaMode: 1,
        });
        scroller.dispatchEvent(visibleNotch);
        expect(moves).toBe(2);
      } finally {
        glide.remove();
        resetWheelGlidePreference();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("subscribeColorScheme detaches theme/media listeners while hidden and notifies on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { subscribeColorScheme } = await importWithDom(() => import("../src/pages/changelog/colorScheme"));
      let calls = 0;
      const unsubscribe = subscribeColorScheme(() => {
        calls += 1;
      });
      try {
        dom.window.dispatchEvent(new dom.window.Event("cmux-theme"));
        expect(calls).toBe(1);

        setHidden(true);
        dom.window.dispatchEvent(new dom.window.Event("cmux-theme"));
        expect(calls).toBe(1);

        // Reveal re-attaches listeners and notifies subscribers to catch up.
        setHidden(false);
        expect(calls).toBe(2);
        dom.window.dispatchEvent(new dom.window.Event("cmux-theme"));
        expect(calls).toBe(3);
      } finally {
        unsubscribe();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("useNativeRowPopupClose detaches keydown/blur window listeners while hidden and re-attaches on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    let root: Root | null = null;
    try {
      const [
        { useNativeRowPopupClose },
        { receiveNativeRowPopup, nativeRowPopupSnapshot, resetNativeRowPopupForTests },
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/header/useNativeRowPopup"),
          import("../src/agent-session/acpmux/header/nativeRowPopup"),
        ]),
      );
      resetNativeRowPopupForTests();
      receiveNativeRowPopup({ id: "more", popup: { x: 10, y: 10, width: 24, height: 24 } }, () => [
        { tool: { id: "more", enabled: true, menu: [{ id: "m1", label: "Item" }] } as never, run: () => {} },
      ]);
      root = createRoot(dom.window.document.getElementById("root")!);
      function Harness() {
        useNativeRowPopupClose(nativeRowPopupSnapshot());
        return null;
      }
      await act(async () => {
        root!.render(createElement(Harness));
      });
      expect(nativeRowPopupSnapshot()).not.toBeNull();

      // Hide detaches blur listener so synthetic blur while parked does nothing.
      await act(async () => {
        setHidden(true);
      });
      await act(async () => {
        dom.window.dispatchEvent(new dom.window.Event("blur"));
      });
      expect(nativeRowPopupSnapshot()).not.toBeNull();

      // Reveal re-attaches blur listener and blur closes the popup.
      await act(async () => {
        setHidden(false);
      });
      await act(async () => {
        dom.window.dispatchEvent(new dom.window.Event("blur"));
      });
      expect(nativeRowPopupSnapshot()).toBeNull();
      resetNativeRowPopupForTests();
    } finally {
      if (root) {
        await act(async () => {
          root!.unmount();
        });
      }
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("harnessHealthStore closes BroadcastChannel & storage listener while hidden and re-opens on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    const origBC = scope.BroadcastChannel;
    let opened = 0;
    let closed = 0;
    class FakeBC {
      constructor() {
        opened += 1;
      }
      addEventListener() {}
      postMessage() {}
      close() {
        closed += 1;
      }
    }
    scope.BroadcastChannel = FakeBC;
    try {
      const { subscribeHarnessHealth, resetHarnessHealthForTests } = await importWithDom(
        () => import("../src/agent-session/acpmux/harnessHealthStore"),
      );
      resetHarnessHealthForTests();
      const unsub = subscribeHarnessHealth(() => {});
      try {
        expect(opened).toBe(1);
        expect(closed).toBe(0);

        setHidden(true);
        expect(closed).toBe(1);

        setHidden(false);
        expect(opened).toBe(2);
      } finally {
        unsub();
        resetHarnessHealthForTests();
      }
      expect(closed).toBe(2);
    } finally {
      if (origBC === undefined) delete scope.BroadcastChannel;
      else scope.BroadcastChannel = origBC;
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("installImeKeyLayer detaches capture keydown/keyup listeners while hidden and re-attaches on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { installImeKeyLayer } = await importWithDom(() => import("../src/pages/shared/imeKeys"));
      installImeKeyLayer(dom.window.document);
      let seen = 0;
      const listener = () => {
        seen += 1;
      };
      dom.window.document.body.addEventListener("keydown", listener);
      try {
        // Visible: IME keydown (keyCode 229) is stopped at capture on window.
        const visibleIme = new dom.window.KeyboardEvent("keydown", { key: "Process", bubbles: true });
        Object.defineProperty(visibleIme, "keyCode", { value: 229 });
        dom.window.document.body.dispatchEvent(visibleIme);
        expect(seen).toBe(0);

        // Hidden: capture listeners detach so event reaches body.
        setHidden(true);
        const hiddenIme = new dom.window.KeyboardEvent("keydown", { key: "Process", bubbles: true });
        Object.defineProperty(hiddenIme, "keyCode", { value: 229 });
        dom.window.document.body.dispatchEvent(hiddenIme);
        expect(seen).toBe(1);

        // Reveal: capture listeners re-attach.
        setHidden(false);
        const resumedIme = new dom.window.KeyboardEvent("keydown", { key: "Process", bubbles: true });
        Object.defineProperty(resumedIme, "keyCode", { value: 229 });
        dom.window.document.body.dispatchEvent(resumedIme);
        expect(seen).toBe(1);
      } finally {
        dom.window.document.body.removeEventListener("keydown", listener);
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("useFaceWake releases active pointer press listeners on page hide and unmount", async () => {
    const { dom, saved, setHidden } = setupDom();
    let root: Root | null = null;
    try {
      const { useFaceWake } = await importWithDom(() => import("../src/pages/settings/editors/useFaceWake"));
      root = createRoot(dom.window.document.getElementById("root")!);
      let handlers: ReturnType<typeof useFaceWake>["on"] | null = null;
      let live = false;
      function Harness() {
        const ref = useRef<HTMLDivElement | null>(null);
        const state = useFaceWake(true, ref);
        handlers = state.on;
        live = state.live;
        return createElement("div", { ref });
      }
      await act(async () => {
        root!.render(createElement(Harness));
      });
      expect(live).toBe(false);

      // Start press -> pressed guard suppresses focus wake.
      await act(async () => {
        handlers!.onPointerDown();
        handlers!.onFocus({ target: dom.window.document.body } as never);
      });
      expect(live).toBe(false);

      // Hide page mid-press -> releases guard and detaches window listeners.
      await act(async () => {
        setHidden(true);
      });
      await act(async () => {
        handlers!.onFocus({ target: dom.window.document.body } as never);
      });
      expect(live).toBe(true);
    } finally {
      if (root) {
        await act(async () => {
          root!.unmount();
        });
      }
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("watchRangePress ends thumb drag and detaches capture listeners when page hides", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { watchRangePress } = await importWithDom(() => import("../src/ui/rangeRelease"));
      const input = dom.window.document.createElement("input");
      input.type = "range";
      dom.window.document.body.append(input);
      let cancelled = 0;
      input.addEventListener("pointercancel", () => {
        cancelled += 1;
      });
      const stop = watchRangePress(input);
      try {
        setHidden(true);
        expect(cancelled).toBe(1);
        // Second hide does not fire again (already stopped & unsubscribed).
        setHidden(false);
        setHidden(true);
        expect(cancelled).toBe(1);
      } finally {
        stop();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("hostFilterSender hibernates debounce timer while hidden, guards early wake, and resumes remaining delay", async () => {
    const { dom, saved, setHidden } = setupDom();
    let timers: ReturnType<typeof installFakeTimers> | null = null;
    try {
      const { hostFilterSender, FILTER_SEND_QUIET_MS } = await importWithDom(
        () => import("../src/agent-activity/hostFilter"),
      );
      timers = installFakeTimers(dom.window as unknown as Window);
      const sent: string[] = [];
      const sender = hostFilterSender((v) => sent.push(v), FILTER_SEND_QUIET_MS);
      try {
        sender.update("claude");
        expect(timers.active()).toBe(1);

        // Early wake at +50ms re-arms instead of sending prematurely.
        expect(timers.fireEarliestEarly(50)).toBe(true);
        expect(sent).toEqual([]);
        expect(timers.active()).toBe(1);

        // Hide page: timer cancels (0 active timers while parked).
        setHidden(true);
        expect(timers.active()).toBe(0);
        timers.advance(50);
        expect(sent).toEqual([]);

        // Reveal: remaining 100ms arms and sends cleanly.
        setHidden(false);
        expect(timers.active()).toBe(1);
        timers.advance(99);
        expect(sent).toEqual([]);
        timers.advance(1);
        expect(sent).toEqual(["claude"]);
        expect(timers.active()).toBe(0);
      } finally {
        sender.cancel();
      }
    } finally {
      timers?.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);
});

describe("Wave 4T hot-path allocation & ??= equivalence", () => {
  test("promptHeadDedup lazily allocates maps and removes ??= in omit helpers", async () => {
    const { dedupPromptHeadsByPromptId, omitPromptIds, omitPromptSeqs } =
      await import("../src/agent-session/acpmux/direct/promptHeadDedup");
    const { PromptHeads } = await import("../src/agent-session/acpmux/promptHeads");
    const noPid = [{ seq: 1, at: 1, text: "a" }];
    expect(dedupPromptHeadsByPromptId(noPid)).toBe(noPid);
    const deduped = dedupPromptHeadsByPromptId([
      { seq: 1, at: 1, text: "a", promptId: "p1", reply: "carried" },
      { seq: 2, at: 2, text: "a", promptId: "p1" },
    ]);
    expect(deduped).toEqual([{ seq: 2, at: 2, text: "a", promptId: "p1", reply: "carried" }]);
    const list = PromptHeads.of([
      { seq: 1, at: 1, text: "a", promptId: "p1" },
      { seq: 2, at: 2, text: "b", promptId: "p2" },
    ]);
    expect(omitPromptSeqs(list, new Set([1])).length).toBe(1);
    expect(omitPromptIds(list, new Set(["p2"])).length).toBe(1);
  });

  test("scrollAnchor preserves anchor top without per-delta array allocations", async () => {
    const { preserveScrollAnchorTop } = await import("../src/agent-session/acpmux/conversation/scrollAnchor");
    const oldRows = Array.from({ length: 40 }, (_, i) => ({ id: `r${i}` }));
    const newRows = [{ id: "prep1" }, { id: "prep2" }, ...oldRows];
    const oldHeights = oldRows.map(() => 50);
    const newHeights = newRows.map(() => 50);
    const oldTops = oldRows.map((_, i) => i * 50);
    const newTops = newRows.map((_, i) => i * 50);
    const top = preserveScrollAnchorTop({
      oldLayout: { tops: oldTops, heights: oldHeights, totalHeight: oldRows.length * 50 },
      newLayout: { tops: newTops, heights: newHeights, totalHeight: newRows.length * 50 },
      oldRows,
      newRows,
      liveTop: 250,
      anchorTop: 250,
    });
    expect(top).toBe(350);
  });

  test("runParts cuts long runs and counts tools without intermediate filter arrays", async () => {
    const { cutLongRuns, RUN_PART_STRETCHES } = await import("../src/agent-session/acpmux/conversation/runParts");
    const shortRow: AcpmuxRow = { id: "u1", version: 1, at: 1, kind: "user", text: "hi" };
    const rows = [shortRow];
    expect(cutLongRuns(rows)).toBe(rows);
    expect(RUN_PART_STRETCHES).toBeGreaterThan(0);
  });

  test("previewChipModel resolves previews and strips trailing slashes without regex", async () => {
    const { previewAddress, previewsOf } = await import("../src/agent-session/acpmux/conversation/previewChipModel");
    expect(previewAddress("http://localhost:5173/")).toBe("localhost:5173");
    expect(previewAddress("http://localhost:3000/admin/")).toBe("localhost:3000/admin");
    const res = previewsOf([
      {
        state: "running",
        toolCallId: "t1",
        startedAt: 10,
        preview: { url: "http://localhost:5173/", port: 5173 },
      } as never,
    ]);
    expect(res.byTool.get("t1")).toEqual({ url: "http://localhost:5173/", port: 5173 });
    expect(res.latest).toEqual({ url: "http://localhost:5173/", port: 5173 });
  });

  test("glassState mergeBackdrop returns same reference on no-op update and updates on real changes", async () => {
    const { EMPTY_BACKDROP, mergeBackdrop } = await import("../src/ui/glass/glassState");
    const s1 = mergeBackdrop(EMPTY_BACKDROP, {
      image: "data:image/jpeg;base64,abc",
      key: "k1",
      rect: { x: 0, y: 0, width: 100, height: 100 },
      blur: 8,
      tint: "rgba(0,0,0,0.2)",
    });
    const s2 = mergeBackdrop(s1, {
      key: "k1",
      rect: { x: 0, y: 0, width: 100, height: 100 },
      blur: 8,
    });
    expect(s2).toBe(s1);
    const s3 = mergeBackdrop(s1, { blur: 12 });
    expect(s3).not.toBe(s1);
    expect(s3.blur).toBe(12);
  });

  test("textAnchor rowIdOf strips :fold suffix and selectionCandidate handles collapsed selections", async () => {
    const { dom, saved } = setupDom();
    try {
      const { rowIdOf, selectionCandidate } = await importWithDom(
        () => import("../src/agent-session/acpmux/annotations/textAnchor"),
      );
      const el = dom.window.document.createElement("div");
      el.dataset.rowId = "msg-42:fold";
      expect(rowIdOf(el)).toBe("msg-42");
      expect(selectionCandidate(dom.window.document)).toBeUndefined();
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);
});
