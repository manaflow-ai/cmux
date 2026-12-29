import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";
import type { AcpmuxBackgroundTask } from "../src/agent-session/acpmux/model";
import type { AppAction } from "../src/diff-viewer/state";
import type { SettingsStore } from "../src/pages/settings/store";
import type { Table } from "../src/agent-session/acpmux/conversation/tableFormats";

const scope = globalThis as Record<string, unknown>;

type TimerEntry = { id: number; callback: () => void; dueAt: number; delayMs: number };

function installFakeTimers(win: Window) {
  let now = 10_000;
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
    now: () => now,
    active: () => entries.size,
    activeWithDelay: (delayMs: number) => {
      let count = 0;
      for (const entry of entries.values()) {
        if (entry.delayMs === delayMs) count += 1;
      }
      return count;
    },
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
    fireByDelayEarly(delayMs: number, elapsedMs: number) {
      let targetEntry: TimerEntry | undefined;
      for (const entry of entries.values()) {
        if (entry.delayMs === delayMs) {
          targetEntry = entry;
          break;
        }
      }
      if (!targetEntry) return false;
      now += elapsedMs;
      entries.delete(targetEntry.id);
      targetEntry.callback();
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
    value: (query: string) => ({
      matches: query === "(max-width: 520px)",
      media: query,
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
    SVGElement: win.SVGElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    PointerEvent: win.MouseEvent,
    WheelEvent: win.WheelEvent,
    customElements: win.customElements,
    localStorage: win.localStorage,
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

describe("Wave 4R parked-tab hibernation", () => {
  test("ThemePicker hibernates hover dwell timer while hidden, guards early wake, and resumes remaining dwell", async () => {
    const { dom, saved, setHidden } = setupDom();
    let root: Root | null = null;
    let timers: ReturnType<typeof installFakeTimers> | null = null;
    try {
      const { ThemePicker, DWELL_MS } = await importWithDom(
        () => import("../src/pages/settings/components/ThemePicker"),
      );
      timers = installFakeTimers(dom.window as unknown as Window);
      root = createRoot(dom.window.document.getElementById("root")!);
      const previews: Array<string | null> = [];
      await act(async () => {
        root!.render(
          createElement(ThemePicker, {
            value: "Nord",
            names: ["Nord", "Dracula", "Solarized"],
            colors: null,
            labelId: "theme-lbl",
            disabled: false,
            configLabel: "Default",
            configColors: undefined,
            onPick: () => {},
            onPreview: (name) => previews.push(name),
          }),
        );
      });
      const trigger = dom.window.document.querySelector<HTMLButtonElement>("[data-theme-picker]")!;
      await act(async () => {
        trigger.click();
      });
      const dracula = [...dom.window.document.querySelectorAll<HTMLElement>('[role="option"]')].find((el) =>
        el.textContent?.includes("Dracula"),
      )!;
      const beforeHover = timers.active();
      await act(async () => {
        dracula.dispatchEvent(new dom.window.MouseEvent("pointermove", { bubbles: true, clientX: 10, clientY: 10 }));
        dracula.dispatchEvent(new dom.window.MouseEvent("mousemove", { bubbles: true, clientX: 12, clientY: 12 }));
        dracula.dispatchEvent(new dom.window.MouseEvent("pointermove", { bubbles: true, clientX: 15, clientY: 15 }));
        dracula.dispatchEvent(new dom.window.MouseEvent("mousemove", { bubbles: true, clientX: 18, clientY: 18 }));
      });
      expect(timers.activeWithDelay(DWELL_MS)).toBe(1);
      expect(timers.active()).toBe(beforeHover + 1);
      expect(previews).toEqual([]);

      // Early wake before DWELL_MS re-arms for remaining 350ms instead of previewing prematurely.
      await act(async () => {
        expect(timers!.fireByDelayEarly(DWELL_MS, 100)).toBe(true);
      });
      expect(previews).toEqual([]);
      expect(timers.activeWithDelay(DWELL_MS - 100)).toBe(1);

      // Hide the page mid-dwell: dwell timer is cancelled while parked.
      await act(async () => {
        setHidden(true);
      });
      expect(timers.activeWithDelay(DWELL_MS - 100)).toBe(0);
      await act(async () => {
        timers!.advance(200);
      });
      expect(previews).toEqual([]);

      // Reveal: remaining DWELL_MS - 300ms = 150ms arms and fires cleanly.
      await act(async () => {
        setHidden(false);
      });
      expect(timers.activeWithDelay(DWELL_MS - 300)).toBe(1);
      await act(async () => {
        timers!.advance(DWELL_MS - 301);
      });
      expect(previews).toEqual([]);
      await act(async () => {
        timers!.advance(1);
      });
      expect(previews).toEqual(["Dracula"]);
      expect(timers.activeWithDelay(DWELL_MS - 300)).toBe(0);
    } finally {
      if (root) {
        await act(async () => {
          root!.unmount();
        });
      }
      timers?.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("WorkspaceOpacity (BackdropScope) hibernates keyboard save debounce timer while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    let root: Root | null = null;
    let timers: ReturnType<typeof installFakeTimers> | null = null;
    try {
      const [{ WorkspaceOpacity }, { SettingsContext }] = await importWithDom(() =>
        Promise.all([
          import("../src/pages/settings/components/BackdropScope"),
          import("../src/pages/settings/context"),
        ]),
      );
      timers = installFakeTimers(dom.window as unknown as Window);
      root = createRoot(dom.window.document.getElementById("root")!);
      const savedValues: Array<number | null> = [];
      const mockStore = {
        previewWorkspaceOpacity: () => {},
        previewWorkspaceBackground: () => {},
        setWorkspaceOpacity: async (_ws: string, opacity: number | null) => {
          savedValues.push(opacity);
          return true;
        },
      } as unknown as SettingsStore;
      await act(async () => {
        root!.render(
          createElement(
            SettingsContext.Provider,
            { value: { store: mockStore, router: {} as never } },
            createElement(WorkspaceOpacity, {
              background: { workspace: "ws-1", title: "Workspace 1", value: "starryNight", opacity: 0.5 },
              onSaved: () => {},
            }),
          ),
        );
      });
      const input = dom.window.document.querySelector<HTMLInputElement>('input[type="range"]')!;
      await act(async () => {
        Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!.call(input, "0.75");
        input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
      });
      expect(timers.active()).toBe(1);
      expect(savedValues).toEqual([]);

      await act(async () => {
        timers!.advance(150);
        setHidden(true);
      });
      expect(timers.active()).toBe(0);

      await act(async () => {
        timers!.advance(100);
        setHidden(false);
      });
      expect(timers.active()).toBe(1);
      expect(savedValues).toEqual([]);

      await act(async () => {
        timers!.advance(150);
      });
      expect(savedValues).toEqual([0.75]);
      expect(timers.active()).toBe(0);
    } finally {
      if (root) {
        await act(async () => {
          root!.unmount();
        });
      }
      timers?.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("BackgroundTaskNote hibernates click open-hold timer while hidden and opens after remaining hold", async () => {
    const { dom, saved, setHidden } = setupDom();
    let root: Root | null = null;
    let timers: ReturnType<typeof installFakeTimers> | null = null;
    let resetDisclosure: (() => void) | null = null;
    let resolveList: ((v: unknown) => void) | undefined;
    try {
      const [{ BackgroundTaskNote, OPEN_HOLD_MS }, { BackgroundTaskOutputContext }, { resetTranscriptDisclosure }] =
        await importWithDom(() =>
          Promise.all([
            import("../src/agent-session/acpmux/conversation/BackgroundTaskNote"),
            import("../src/agent-session/acpmux/conversation/backgroundTaskOutput"),
            import("../src/agent-session/acpmux/conversation/transcriptDisclosureModel"),
          ]),
        );
      resetDisclosure = resetTranscriptDisclosure;
      timers = installFakeTimers(dom.window as unknown as Window);
      root = createRoot(dom.window.document.getElementById("root")!);
      const pendingList = new Promise((resolve) => {
        resolveList = resolve;
      });
      const task: AcpmuxBackgroundTask = {
        toolCallId: "tc-w4r-hold",
        command: "bun test",
        state: "completed",
        exitCode: 0,
      };
      await act(async () => {
        root!.render(
          createElement(
            BackgroundTaskOutputContext.Provider,
            {
              value: {
                sessionId: "s-w4r",
                source: {
                  listProcesses: () => pendingList,
                  tailProcess: () => Promise.resolve({}),
                },
              },
            },
            createElement(BackgroundTaskNote, { task }),
          ),
        );
      });
      const btn = dom.window.document.querySelector<HTMLButtonElement>("button.cv-bgtask")!;
      expect(btn.getAttribute("aria-expanded")).toBe("false");
      await act(async () => {
        btn.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, clientX: 10, clientY: 10 }));
      });
      expect(timers.activeWithDelay(OPEN_HOLD_MS)).toBe(1);
      expect(btn.getAttribute("aria-expanded")).toBe("false");

      // Advance 500ms then park tab: hold timer hibernates (0 hold timers while hidden).
      await act(async () => {
        timers!.advance(500);
        setHidden(true);
      });
      expect(timers.activeWithDelay(OPEN_HOLD_MS)).toBe(0);
      expect(btn.getAttribute("aria-expanded")).toBe("false");

      // Advance 500ms while hidden (still closed), then reveal: 500ms remain.
      await act(async () => {
        timers!.advance(500);
        setHidden(false);
      });
      expect(timers.activeWithDelay(OPEN_HOLD_MS - 1000)).toBe(1);
      expect(btn.getAttribute("aria-expanded")).toBe("false");

      await act(async () => {
        timers!.advance(OPEN_HOLD_MS - 1000);
      });
      expect(btn.getAttribute("aria-expanded")).toBe("true");
      expect(timers.activeWithDelay(OPEN_HOLD_MS - 1000)).toBe(0);
    } finally {
      resolveList?.({ processes: [] });
      if (root) {
        await act(async () => {
          root!.unmount();
        });
      }
      resetDisclosure?.();
      timers?.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("DiagramViewer detaches wheel and gesture listeners while hidden and re-attaches on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    let root: Root | null = null;
    try {
      const { DiagramViewer } = await importWithDom(
        () => import("../src/agent-session/acpmux/conversation/DiagramViewer"),
      );
      root = createRoot(dom.window.document.getElementById("root")!);
      const svg = dom.window.document.createElementNS("http://www.w3.org/2000/svg", "svg");
      svg.setAttribute("viewBox", "0 0 100 50");
      await act(async () => {
        root!.render(createElement(DiagramViewer, { svg, title: "Chart", onClose: () => {} }));
      });
      const stage = dom.window.document.querySelector<HTMLDivElement>(".acpmux-image-viewer-stage")!;
      const zoomBtn = () => dom.window.document.querySelector<HTMLButtonElement>(".acpmux-diagram-viewer-zoom")!;
      expect(zoomBtn().textContent).toBe("100%");

      // While hidden, wheel listener is detached so ctrl-wheel does not zoom or preventDefault.
      await act(async () => {
        setHidden(true);
      });
      const hiddenWheel = new dom.window.WheelEvent("wheel", {
        bubbles: true,
        cancelable: true,
        ctrlKey: true,
        deltaY: -50,
      });
      await act(async () => {
        stage.dispatchEvent(hiddenWheel);
      });
      expect(hiddenWheel.defaultPrevented).toBe(false);
      expect(zoomBtn().textContent).toBe("100%");

      // Reveal re-attaches wheel listener and zooming works immediately.
      await act(async () => {
        setHidden(false);
      });
      const visibleWheel = new dom.window.WheelEvent("wheel", {
        bubbles: true,
        cancelable: true,
        ctrlKey: true,
        deltaY: -50,
      });
      await act(async () => {
        stage.dispatchEvent(visibleWheel);
      });
      expect(visibleWheel.defaultPrevented).toBe(true);
      expect(zoomBtn().textContent).not.toBe("100%");
    } finally {
      if (root) {
        await act(async () => {
          root!.unmount();
        });
      }
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("useRowPresence hibernates leave settle timer while hidden and settles cleanly on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    let root: Root | null = null;
    let timers: ReturnType<typeof installFakeTimers> | null = null;
    try {
      const { useRowPresence } = await importWithDom(() => import("../src/agent-session/acpmux/rowPresence"));
      timers = installFakeTimers(dom.window as unknown as Window);
      root = createRoot(dom.window.document.getElementById("root")!);
      let latestRows: readonly string[] = [];
      let latestLeave: string | undefined;
      function Harness({ rows }: { rows: readonly string[] }) {
        const result = useRowPresence(rows, true, "ctx");
        latestRows = result.rows;
        latestLeave = result.motion("b");
        return null;
      }
      await act(async () => {
        root!.render(createElement(Harness, { rows: ["a", "b"] }));
      });
      expect(latestRows).toEqual(["a", "b"]);
      await act(async () => {
        root!.render(createElement(Harness, { rows: ["a"] }));
      });
      expect(latestRows).toEqual(["a", "b"]);
      expect(latestLeave).toBe("leave");
      expect(timers.active()).toBe(1);

      // Park tab: timer drops to 0.
      await act(async () => {
        setHidden(true);
      });
      expect(timers.active()).toBe(0);
      await act(async () => {
        timers!.advance(500);
      });
      expect(latestRows).toEqual(["a", "b"]);

      // Reveal tab: timer already past due -> settles on resume tick.
      await act(async () => {
        setHidden(false);
        timers!.advance(0);
      });
      expect(latestRows).toEqual(["a"]);
      expect(latestLeave).toBeUndefined();
      expect(timers.active()).toBe(0);
    } finally {
      if (root) {
        await act(async () => {
          root!.unmount();
        });
      }
      timers?.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("diff-viewer page-effects detaches dismiss listeners while hidden and re-attaches on reveal", async () => {
    const hadDiffLangs = "__cmuxDiffLanguages" in scope;
    const prevDiffLangs = scope.__cmuxDiffLanguages;
    const { dom, saved, setHidden } = setupDom();
    let root: Root | null = null;
    try {
      const { useOptionsDismiss, useFileSearchDismiss } = await importWithDom(
        () => import("../src/diff-viewer/page-effects"),
      );
      root = createRoot(dom.window.document.getElementById("root")!);
      const actions: AppAction[] = [];
      function Harness({ optionsOpen, searchOpen }: { optionsOpen: boolean; searchOpen: boolean }) {
        useOptionsDismiss(optionsOpen, (action) => actions.push(action));
        useFileSearchDismiss(searchOpen, (action) => actions.push(action));
        return null;
      }
      await act(async () => {
        root!.render(createElement(Harness, { optionsOpen: true, searchOpen: true }));
      });
      await act(async () => {
        setHidden(true);
      });
      await act(async () => {
        dom.window.document.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true }));
        dom.window.document.dispatchEvent(
          new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }),
        );
      });
      expect(actions).toEqual([]);

      await act(async () => {
        setHidden(false);
      });
      await act(async () => {
        dom.window.document.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true }));
      });
      await act(async () => {
        root!.render(createElement(Harness, { optionsOpen: false, searchOpen: true }));
      });
      await act(async () => {
        dom.window.document.dispatchEvent(
          new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }),
        );
      });
      expect(actions).toEqual([
        { type: "set-options-open", open: false },
        { type: "set-file-search-open", open: false },
      ]);
    } finally {
      if (root) {
        await act(async () => {
          root!.unmount();
        });
      }
      await teardownDom(saved, { window: dom.window });
      if (hadDiffLangs) scope.__cmuxDiffLanguages = prevDiffLangs;
      else delete scope.__cmuxDiffLanguages;
    }
  }, 15_000);

  test("plainPaste hibernates window keydown/paste listeners while hidden and re-attaches on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { installPlainPaste, isPlainPaste, plainPasteRunning } = await importWithDom(
        () => import("../src/agent-session/acpmux/composer/plainPaste"),
      );
      installPlainPaste(dom.window.document);
      // Hide page: keydown/paste listeners detach and ignore events.
      setHidden(true);
      dom.window.dispatchEvent(
        new dom.window.KeyboardEvent("keydown", { key: "v", code: "KeyV", metaKey: true, shiftKey: true }),
      );
      const hiddenPaste = new dom.window.Event("paste");
      dom.window.dispatchEvent(hiddenPaste);
      expect(isPlainPaste(hiddenPaste)).toBe(false);
      expect(plainPasteRunning(dom.window.document)).toBe(false);

      // Reveal page: listeners re-attach and plain paste works normally.
      setHidden(false);
      dom.window.dispatchEvent(
        new dom.window.KeyboardEvent("keydown", { key: "v", code: "KeyV", metaKey: true, shiftKey: true }),
      );
      const visiblePaste = new dom.window.Event("paste");
      dom.window.dispatchEvent(visiblePaste);
      expect(isPlainPaste(visiblePaste)).toBe(true);
      expect(plainPasteRunning(dom.window.document)).toBe(true);
      // Hiding clears running state and cancels macrotask cleanup timer cleanly.
      setHidden(true);
      expect(plainPasteRunning(dom.window.document)).toBe(false);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("createScrollPacer cancels pending rAF on hide, coalesces hidden updates, and commits once on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { createScrollPacer } = await importWithDom(() => import("../src/agent-session/acpmux/scrollPacer"));
      const frames = new Map<number, FrameRequestCallback>();
      let nextHandle = 1;
      const committed: Array<{ top: number; atLatest: boolean }> = [];
      const pacer = createScrollPacer(
        (frame) => committed.push(frame),
        (cb) => {
          const id = nextHandle++;
          frames.set(id, cb);
          return id;
        },
        (id) => {
          frames.delete(id);
        },
      );

      pacer.enqueue({ top: 100, atLatest: false });
      expect(frames.size).toBe(1);

      // Hide cancels active rAF while preserving queued frame.
      setHidden(true);
      expect(frames.size).toBe(0);
      // Updates while hidden coalesce with 0 rAF requests.
      pacer.enqueue({ top: 240, atLatest: true });
      pacer.enqueue({ top: 320, atLatest: true });
      expect(frames.size).toBe(0);
      expect(committed).toEqual([]);

      // Reveal re-arms 1 rAF and commits only the latest coalesced frame.
      setHidden(false);
      expect(frames.size).toBe(1);
      const [id, cb] = [...frames.entries()][0]!;
      frames.delete(id);
      cb(16);
      expect(committed).toEqual([{ top: 320, atLatest: true }]);
      expect(frames.size).toBe(0);
      pacer.cancel();
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);
});

describe("Wave 4R hot-path allocation & parsing equivalence", () => {
  test("tableFormats preserves exact Markdown, TSV, and HTML output without padded arrays", async () => {
    const { hasHeader, tableHtml, tableMarkdown, tableTsv } =
      await import("../src/agent-session/acpmux/conversation/tableFormats");
    const table: Table = {
      align: ["left", "center", "right"],
      header: ["Name", "Code | Tag"],
      rows: [["Alpha", "a<b\nline2", "42"], ["Beta"]],
    };
    expect(hasHeader(table)).toBe(true);
    expect(tableMarkdown(table)).toBe(
      "| Name | Code \\| Tag |  |\n| :--- | :---: | ---: |\n| Alpha | a<b\nline2 | 42 |\n| Beta |  |  |",
    );
    expect(tableTsv(table)).toBe("Name\tCode | Tag\t\nAlpha\ta<b line2\t42\nBeta\t\t");
    expect(tableHtml(table)).toBe(
      '<table><thead><tr><th style="text-align:left">Name</th><th style="text-align:center">Code | Tag</th><th style="text-align:right"></th></tr></thead><tbody><tr><td style="text-align:left">Alpha</td><td style="text-align:center">a&lt;b<br>line2</td><td style="text-align:right">42</td></tr><tr><td style="text-align:left">Beta</td><td style="text-align:center"></td><td style="text-align:right"></td></tr></tbody></table>',
    );
    const headless: Table = { align: [], header: ["  ", ""], rows: [["x", "y"]] };
    expect(hasHeader(headless)).toBe(false);
    expect(tableTsv(headless)).toBe("x\ty");
  });

  test("viewer-empty ops preserves recents sorting, baseName, tildePath, parseDiffLost, and isMarkdownName", async () => {
    const { baseName, isMarkdownName, parseDiffLost, parseRecents, tildePath } =
      await import("../src/viewer-empty/ops");
    expect(
      parseRecents({
        items: [
          { path: "/b", openedAt: 200 },
          { path: "", openedAt: 999 },
          { path: "/a", openedAt: 100 },
        ],
      }),
    ).toEqual([
      { path: "/b", openedAt: 200 },
      { path: "/a", openedAt: 100 },
    ]);
    expect(
      parseRecents({
        items: [
          { path: "/a", openedAt: 100 },
          { path: "/c", openedAt: 300 },
          { path: "/b", openedAt: 200 },
        ],
      }),
    ).toEqual([
      { path: "/c", openedAt: 300 },
      { path: "/b", openedAt: 200 },
      { path: "/a", openedAt: 100 },
    ]);
    expect(baseName("/Users/leo/repo///")).toBe("repo");
    expect(baseName("///")).toBe("///");
    expect(baseName("plain")).toBe("plain");
    expect(tildePath("/Users/leo/repo", "/Users/leo/")).toBe("~/repo");
    expect(parseDiffLost({ lost: { kind: "machine", path: "/a", machine: "" } })).toEqual({
      kind: "machine",
      path: "/a",
      machine: undefined,
    });
    expect(isMarkdownName("README.MDX")).toBe(true);
    expect(isMarkdownName("notes.txt")).toBe(false);
  });

  test("subsessionCallCardModel streams word comparisons without splitting full prompt", async () => {
    const { repeatsPrompt, sessionLine } =
      await import("../src/agent-session/acpmux/conversation/subsessionCallCardModel");
    const hugePrompt = `Fix parser bugs in lexer ${"extra ".repeat(5000)}end...`;
    expect(repeatsPrompt("Fix parser bug…", hugePrompt)).toBe(true);
    expect(repeatsPrompt("Fix parser bug", hugePrompt)).toBe(false);
    expect(repeatsPrompt("Working on: Fix parser bugs...", hugePrompt)).toBe(true);
    expect(repeatsPrompt("Fix parser...", "Fix parser...")).toBe(true);
    expect(repeatsPrompt("...", hugePrompt)).toBe(false);
    expect(sessionLine("Fix parser bugs…", "boom", true, hugePrompt)).toBe("boom");
    expect(sessionLine("Fix parser bugs…", undefined, false, hugePrompt)).toBeUndefined();
  });

  test("queuedMessageCardModel heldFiles preserves file, document, and audio entries", async () => {
    const { heldFiles } = await import("../src/agent-session/acpmux/conversation/queuedMessageCardModel");
    expect(heldFiles(undefined)).toEqual([]);
    expect(
      heldFiles([
        { kind: "document", name: "spec.pdf", mimeType: "application/pdf", size: 120 },
        { kind: "audio", name: "clip.m4a", companionOf: 0 },
        { kind: "audio", name: "note.wav" },
      ]),
    ).toEqual([{ name: "spec.pdf", mimeType: "application/pdf", size: 120 }, { name: "note.wav" }]);
  });

  test("shikiLanguages resolves bundled names, extensions, and ignores prototype keys", async () => {
    const { fileLanguage, isHighlighted } = await import("../src/agent-session/acpmux/shikiLanguages");
    expect(isHighlighted("typescript")).toBe(true);
    expect(isHighlighted("ts")).toBe(true);
    expect(fileLanguage("/src/app/Makefile")).toBe("make");
    expect(fileLanguage("/src/lib/main.rs")).toBe("rust");
    expect(fileLanguage("/src/lib/toString")).toBe("text");
    expect(fileLanguage("/src/lib/foo.constructor")).toBe("text");
    expect(fileLanguage("/src/lib/trailing.")).toBe("text");
  });

  test("settingsLinks resolves cards, bare focus, missing targets, and paths via O(1) maps", async () => {
    const { cardHome, resolveSettingsLink, splitSettingsPath } = await import("../src/pages/settings/settingsLinks");
    expect(splitSettingsPath("/appearance/theme/")).toEqual({ section: "appearance", focus: "theme" });
    expect(splitSettingsPath("a/b/c")).toEqual({ section: "a", focus: "b.c" });
    expect(splitSettingsPath("///")).toEqual({ section: undefined, focus: undefined });
    expect(cardHome("machines")).not.toBeNull();
    expect(resolveSettingsLink("menus", "tab")).toMatchObject({ section: "menus", focus: "tab", missing: null });
    expect(resolveSettingsLink("appearance", "nonexistentToken")).toMatchObject({ missing: "nonexistentToken" });
  });
});
