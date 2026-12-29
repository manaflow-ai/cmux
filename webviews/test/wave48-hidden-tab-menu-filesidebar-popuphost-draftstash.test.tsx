// l10n-allow-file: unit test fixtures for hidden-tab guards in Menu, FileSidebar, popupHost, and useDraftStash.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { PopupHost } from "../src/ui/popupHost";
import { resetStashForTests, type StashTransport } from "../src/agent-session/acpmux/composer/draftStash";
import { teardownDom } from "./support/domTeardown";

const cleanups: (() => void | Promise<void>)[] = [];
afterEach(async () => {
  resetStashForTests(undefined);
  while (cleanups.length) {
    await cleanups.pop()?.();
  }
});

function setupDom(initialHidden = false) {
  const dom = new JSDOM('<!doctype html><div id="root"></div>', {
    url: "https://cmux.test/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  const doc = win.document;

  let hidden = initialHidden;
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    get: () => hidden,
  });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });

  const rafMap = new Map<number, FrameRequestCallback>();
  let nextRafId = 1;
  let rafScheduled = 0;
  let fakeNow = 1000;
  const raf = (cb: FrameRequestCallback) => {
    const id = nextRafId++;
    rafScheduled += 1;
    rafMap.set(id, cb);
    return id;
  };
  const caf = (id: number) => {
    rafMap.delete(id);
  };
  Object.assign(win, {
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
  });
  Object.defineProperty(win, "innerHeight", { configurable: true, value: 100 });
  Object.defineProperty(win, "innerWidth", { configurable: true, value: 500 });

  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "HTMLTemplateElement",
    "customElements",
    "Element",
    "Node",
    "MutationObserver",
    "ResizeObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "innerHeight",
    "innerWidth",
    "IS_REACT_ACT_ENVIRONMENT",
  ] as const;
  const saved = keys.map((k) => [k, k in scope, scope[k]] as const);

  Object.assign(scope, {
    window: win,
    document: doc,
    navigator: win.navigator,
    HTMLElement: win.HTMLElement,
    HTMLTemplateElement: win.HTMLTemplateElement,
    customElements: win.customElements,
    Element: win.Element,
    Node: win.Node,
    MutationObserver: win.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    innerHeight: 100,
    innerWidth: 500,
    IS_REACT_ACT_ENVIRONMENT: true,
  });

  cleanups.push(async () => {
    await teardownDom(saved, { window: win });
  });

  const setHidden = (next: boolean) => {
    hidden = next;
    doc.dispatchEvent(new win.Event("visibilitychange"));
  };
  const flushRafs = () => {
    const entries = Array.from(rafMap.entries());
    rafMap.clear();
    fakeNow += 16;
    for (const [, cb] of entries) cb(fakeNow);
  };

  return {
    dom,
    win,
    doc,
    setHidden,
    flushRafs,
    getRafScheduled: () => rafScheduled,
    getPendingRafCount: () => rafMap.size,
  };
}

describe("Wave 48: hidden-tab guards in FileSidebar, popupHost, useDraftStash, and Menu", () => {
  test("FileSidebar ignores resize drag while hidden and cancels active drag rAF immediately on hide", async () => {
    const env = setupDom(true);
    const { FileSidebar } = await import("../src/pages/files/FileSidebar");
    const container = env.doc.getElementById("root")!;
    const root: Root = createRoot(container);
    cleanups.push(() => act(() => root.unmount()));

    const resized: number[] = [];
    const noop = () => {};
    await act(async () => {
      root.render(
        createElement(FileSidebar, {
          root: { folder: "/repo", name: "repo" },
          homeDir: "/Users/test",
          recentFolders: [],
          draggingPath: undefined,
          rows: [],
          rootState: undefined,
          selectedPath: undefined,
          activePath: undefined,
          width: 260,
          creatingIn: null,
          onResizeWidth: (next: number) => resized.push(next),
          onRefresh: noop,
          onSelectPath: noop,
          onExpandDir: noop,
          onCollapseDir: noop,
          onToggleDir: noop,
          onOpenFile: noop,
          onStartCreate: noop,
          onCommitCreate: noop,
          onCancelCreate: noop,
          onChooseFolder: noop,
          onOpenFolder: noop,
          onStartDrag: noop,
        }),
      );
    });

    const handle = container.querySelector<HTMLElement>(".fv-sb-resize");
    expect(handle).not.toBeNull();

    // Pointerdown while hidden does not arm window drag listeners or schedule rAFs.
    const beforeHiddenDrag = env.getRafScheduled();
    await act(async () => {
      handle!.dispatchEvent(new env.win.MouseEvent("pointerdown", { bubbles: true, clientX: 300 }));
      env.win.dispatchEvent(new env.win.MouseEvent("pointermove", { bubbles: true, clientX: 240 }));
    });
    expect(env.getRafScheduled()).toBe(beforeHiddenDrag);
    expect(resized).toEqual([]);

    // Visible drag schedules rAF; hiding mid-drag cancels rAF and removes window listeners immediately.
    env.setHidden(false);
    await act(async () => {
      handle!.dispatchEvent(new env.win.MouseEvent("pointerdown", { bubbles: true, clientX: 300 }));
      env.win.dispatchEvent(new env.win.MouseEvent("pointermove", { bubbles: true, clientX: 260 }));
    });
    expect(env.getPendingRafCount()).toBeGreaterThan(0);

    await act(async () => {
      env.setHidden(true);
    });
    expect(env.getPendingRafCount()).toBe(0);

    // Subsequent pointermove after hide must not schedule rAF or resize.
    const afterHideRafs = env.getRafScheduled();
    env.win.dispatchEvent(new env.win.MouseEvent("pointermove", { bubbles: true, clientX: 200 }));
    expect(env.getRafScheduled()).toBe(afterHideRafs);
    expect(resized).toEqual([]);
  });

  test("useEscapingPopup defers hidden measurements until visible return and cancels pending rAF on hide", async () => {
    const env = setupDom(true);
    const { useEscapingPopup } = await import("../src/ui/popupHost");

    const shell = env.doc.createElement("div");
    const menu = env.doc.createElement("div");
    menu.setAttribute("role", "menu");
    const item = env.doc.createElement("button");
    item.setAttribute("role", "menuitem");
    item.textContent = "Action";
    menu.appendChild(item);
    shell.appendChild(menu);
    env.doc.body.appendChild(shell);

    Object.defineProperty(menu, "offsetHeight", { configurable: true, value: 140 });
    Object.defineProperty(menu, "scrollHeight", { configurable: true, value: 140 });
    menu.getBoundingClientRect = () =>
      ({
        left: 10,
        top: 20,
        right: 160,
        bottom: 160,
        width: 150,
        height: 140,
        x: 10,
        y: 20,
        toJSON: () => ({}),
      }) as DOMRect;

    let anchorReads = 0;
    let showCalls = 0;
    const host: PopupHost = {
      owner: () => null,
      show: async () => {
        showCalls += 1;
        return { shown: true };
      },
      update: () => {},
      hide: () => {},
      listen: () => () => {},
    };

    function Probe() {
      useEscapingPopup(
        host,
        menu,
        () => ({
          getBoundingClientRect: () => {
            anchorReads += 1;
            return {
              left: 10,
              top: 10,
              right: 80,
              bottom: 30,
              width: 70,
              height: 20,
              x: 10,
              y: 10,
              toJSON: () => ({}),
            } as DOMRect;
          },
        }),
        { side: "bottom", align: "start", gap: 4, kind: "menu", shell },
      );
      return null;
    }

    const container = env.doc.getElementById("root")!;
    const root: Root = createRoot(container);
    cleanups.push(() => act(() => root.unmount()));

    const beforeMountRafs = env.getRafScheduled();
    await act(async () => {
      root.render(createElement(Probe));
    });
    expect(env.getRafScheduled()).toBe(beforeMountRafs);
    expect(anchorReads).toBe(0);
    expect(showCalls).toBe(0);

    // Becoming visible schedules the deferred measure frame; hiding before it fires cancels it again.
    await act(async () => {
      env.setHidden(false);
    });
    expect(env.getPendingRafCount()).toBe(1);

    await act(async () => {
      env.setHidden(true);
    });
    expect(env.getPendingRafCount()).toBe(0);
    expect(anchorReads).toBe(0);

    // Returning to visible and flushing rAF measures and hands off cleanly.
    await act(async () => {
      env.setHidden(false);
    });
    await act(async () => {
      env.flushRafs();
    });
    expect(anchorReads).toBeGreaterThan(0);
    expect(showCalls).toBe(1);
  });

  test("useDraftStash unstash settles without hanging on a suspended rAF when hidden or when page hides mid-wait", async () => {
    const env = setupDom(true);
    const { useDraftStash } = await import("../src/agent-session/acpmux/composer/useDraftStash");

    const dropped: string[] = [];
    const restored: string[] = [];
    const entry = { id: "d1", text: "saved draft", attachments: [], at: 1 };
    const transport: StashTransport = {
      list: async () => [entry],
      push: async () => [entry],
      get: async () => ({ draft: entry }),
      drop: async (_chat, id) => {
        dropped.push(id);
        return [];
      },
      move: async () => [],
    };
    resetStashForTests(transport);

    let api: ReturnType<typeof useDraftStash> | undefined;
    function Harness() {
      api = useDraftStash("chat-1", {
        held: () => ({ text: "", attachments: [] }),
        clear: () => {},
        loading: () => false,
        restore: (text) => restored.push(text),
        takeKeys: () => {},
      });
      return null;
    }

    const container = env.doc.getElementById("root")!;
    const root: Root = createRoot(container);
    cleanups.push(() => act(() => root.unmount()));

    await act(async () => {
      root.render(createElement(Harness));
    });

    // Unstashing while hidden completes dropStashed via microtask without queuing a suspended rAF.
    const beforeHiddenUnstash = env.getRafScheduled();
    await act(async () => {
      api!.unstash("d1");
      await Promise.resolve();
      await Promise.resolve();
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(env.getRafScheduled()).toBe(beforeHiddenUnstash);
    expect(restored).toEqual(["saved draft"]);
    expect(dropped).toEqual(["d1"]);

    // Unstashing while visible queues a rAF; hiding mid-wait cancels rAF and finishes dropStashed immediately.
    env.setHidden(false);
    await act(async () => {
      api!.unstash("d1");
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(env.getPendingRafCount()).toBe(1);
    expect(dropped).toEqual(["d1"]);

    await act(async () => {
      env.setHidden(true);
      await Promise.resolve();
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(env.getPendingRafCount()).toBe(0);
    expect(dropped).toEqual(["d1", "d1"]);
  });

  test("Menu item-aligned scroll arrows skip auto-scroll while hidden and cancel active rAF loop on hide", async () => {
    const env = setupDom(true);
    const { Menu, MenuPopup, MenuRadioGroup, MenuRadioItem } = await import("../src/ui/Menu");
    const container = env.doc.getElementById("root")!;
    const root: Root = createRoot(container);
    cleanups.push(() => act(() => root.unmount()));

    await act(async () => {
      root.render(
        createElement(
          Menu,
          { open: true },
          createElement(
            MenuPopup,
            { itemAligned: true, scroll: true },
            createElement(
              MenuRadioGroup,
              { value: "a" },
              createElement(MenuRadioItem, { value: "a" }, "Alpha"),
              createElement(MenuRadioItem, { value: "b" }, "Beta"),
            ),
          ),
        ),
      );
    });

    const downArrow = env.doc.querySelector<HTMLElement>('.ui-menu-scroll-arrow[data-dir="down"]');
    expect(downArrow).not.toBeNull();

    // Flush any Base UI mount/positioning frames before probing scroll-arrow auto-scroll.
    await act(async () => {
      env.flushRafs();
      env.flushRafs();
    });
    expect(env.getPendingRafCount()).toBe(0);

    // Pointerenter while hidden queues zero auto-scroll rAFs.
    const beforeHiddenEnter = env.getRafScheduled();
    await act(async () => {
      downArrow!.dispatchEvent(new env.win.MouseEvent("pointerover", { bubbles: true }));
    });
    expect(env.getRafScheduled()).toBe(beforeHiddenEnter);

    // Visible pointerenter starts the auto-scroll rAF loop; hiding immediately cancels it without flushing rAF.
    env.setHidden(false);
    await act(async () => {
      downArrow!.dispatchEvent(new env.win.MouseEvent("pointerout", { bubbles: true }));
      downArrow!.dispatchEvent(new env.win.MouseEvent("pointerover", { bubbles: true }));
    });
    expect(env.getPendingRafCount()).toBeGreaterThan(0);

    await act(async () => {
      env.setHidden(true);
    });
    expect(env.getPendingRafCount()).toBe(0);
  });
});
