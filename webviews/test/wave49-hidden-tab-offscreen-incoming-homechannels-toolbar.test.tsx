// l10n-allow-file: unit test fixtures for hidden-tab guards in offscreenMotion, FilesToolbar, IncomingMessageCard, and HomeChannelsPage.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { endOffscreenMotion } from "../src/agent-session/acpmux/conversation/offscreenMotion";
import { teardownDom } from "./support/domTeardown";

const cleanups: (() => void | Promise<void>)[] = [];
afterEach(async () => {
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

describe("Wave 49: hidden-tab guards in offscreenMotion and FilesToolbar", () => {
  test("endOffscreenMotion skips hidden mutation rAFs, scroll dirty-clear rAFs, and hidden animationstart reads until visible", async () => {
    const env = setupDom(true);
    const scroller = env.doc.createElement("div");
    scroller.className = "acpmux-scroll";
    const row = env.doc.createElement("div");
    row.className = "acpmux-row";
    const leaf = env.doc.createElement("span");
    row.appendChild(leaf);
    scroller.appendChild(row);
    env.doc.body.appendChild(scroller);

    let scrollerRectReads = 0;
    scroller.getBoundingClientRect = () => {
      scrollerRectReads += 1;
      return {
        left: 0,
        top: 0,
        right: 600,
        bottom: 400,
        width: 600,
        height: 400,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    row.getBoundingClientRect = () =>
      ({
        left: 0,
        top: 600,
        right: 600,
        bottom: 640,
        width: 600,
        height: 40,
        x: 0,
        y: 600,
        toJSON: () => ({}),
      }) as DOMRect;
    leaf.getBoundingClientRect = () =>
      ({
        left: 0,
        top: 600,
        right: 600,
        bottom: 640,
        width: 600,
        height: 40,
        x: 0,
        y: 600,
        toJSON: () => ({}),
      }) as DOMRect;

    let leafAnimReads = 0;
    (leaf as unknown as { getAnimations: () => Animation[] }).getAnimations = () => {
      leafAnimReads += 1;
      return [];
    };
    (row as unknown as { getAnimations: () => Animation[] }).getAnimations = () => [];
    let docAnimReads = 0;
    (env.doc as unknown as { getAnimations: () => Animation[] }).getAnimations = () => {
      docAnimReads += 1;
      return [];
    };

    const stop = endOffscreenMotion(scroller);
    cleanups.push(stop);

    const beforeHidden = env.getRafScheduled();
    // Scroll while hidden must not schedule dirtyClearRaf.
    scroller.dispatchEvent(new env.win.Event("scroll"));
    // animationstart while hidden must not read getAnimations() or getBoundingClientRect().
    leaf.dispatchEvent(new env.win.Event("animationstart", { bubbles: true }));
    // DOM mutation while hidden must not schedule judge rAF.
    const added = env.doc.createElement("div");
    added.className = "acpmux-row";
    scroller.appendChild(added);
    await Promise.resolve();
    await Promise.resolve();

    expect(env.getRafScheduled()).toBe(beforeHidden);
    expect(scrollerRectReads).toBe(0);
    expect(leafAnimReads).toBe(0);
    expect(docAnimReads).toBe(0);

    // Becoming visible schedules the deferred judge frame; hiding before it fires cancels it again.
    env.setHidden(false);
    expect(env.getPendingRafCount()).toBe(1);

    env.setHidden(true);
    expect(env.getPendingRafCount()).toBe(0);
    expect(docAnimReads).toBe(0);

    // Returning to visible and flushing rAF runs judge cleanly.
    env.setHidden(false);
    expect(env.getPendingRafCount()).toBe(1);
    env.flushRafs();
    expect(docAnimReads).toBe(1);
  });

  test("FilesToolbar quick-open defers focus rAF while hidden and focuses input cleanly on visible return", async () => {
    const env = setupDom(true);
    const { FilesToolbar } = await import("../src/pages/files/FilesToolbar");
    const container = env.doc.getElementById("root")!;
    const root: Root = createRoot(container);
    cleanups.push(() => act(() => root.unmount()));

    const noop = () => {};
    const beforeMountRafs = env.getRafScheduled();
    await act(async () => {
      root.render(
        <FilesToolbar
          activeFile={null}
          canGoBack={false}
          canGoForward={false}
          mdMode="preview"
          wordWrap={true}
          minimap={false}
          reading={{ font: "sans", size: 15, width: "68ch" }}
          sidebarOpen={true}
          quickOpen={true}
          searchQuery=""
          searchIndex={0}
          searchHits={[]}
          recents={[]}
          onGoBack={noop}
          onGoForward={noop}
          onGoHome={noop}
          onSave={noop}
          onSetMdMode={noop}
          onToggleWordWrap={noop}
          onToggleMinimap={noop}
          onChangeReading={noop}
          onOpenInTab={noop}
          onCopyRelative={noop}
          onCopyFull={noop}
          onNewFile={noop}
          onRefresh={noop}
          onToggleQuickOpen={noop}
          onCloseQuickOpen={noop}
          onFocusHomeSearch={noop}
          onSearchChange={noop}
          onSearchKeyDown={noop}
          onPickHit={noop}
          onOpenRecent={noop}
          onToggleSidebar={noop}
        />,
      );
    });

    const input = container.querySelector<HTMLInputElement>(".fv-quick-input");
    expect(input).not.toBeNull();
    // While hidden, no suspended rAF is queued and input is not focused.
    expect(env.getRafScheduled()).toBe(beforeMountRafs);
    expect(env.doc.activeElement).not.toBe(input);

    // Becoming visible schedules focus rAF; hiding before it fires cancels it.
    await act(async () => {
      env.setHidden(false);
    });
    expect(env.getPendingRafCount()).toBe(1);

    await act(async () => {
      env.setHidden(true);
    });
    expect(env.getPendingRafCount()).toBe(0);
    expect(env.doc.activeElement).not.toBe(input);

    // Returning to visible and flushing rAF focuses the quick-open input cleanly.
    await act(async () => {
      env.setHidden(false);
    });
    await act(async () => {
      env.flushRafs();
    });
    expect(env.doc.activeElement).toBe(input);
  });
});
