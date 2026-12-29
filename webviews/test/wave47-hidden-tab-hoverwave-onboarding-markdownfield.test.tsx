// l10n-allow-file: unit test fixtures for hidden-tab rAF and paste-scroll guards.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import {
  HoverWave,
  WAVE_ATTRIBUTE,
  WAVE_PROPERTY,
  WAVE_STATE_ATTRIBUTE,
  ZipperWave,
} from "../src/agent-session/acpmux/threadMinimap/hoverWave";
import { ROW_PITCH, WAVE_SHAPES } from "../src/agent-session/acpmux/threadMinimap/model";
import type { ImmersivePayload } from "../src/pages/onboarding/immersive/ImmersiveOnboarding";
import type { PageClient } from "../src/pages/shared/pageClient";
import type { Strings } from "../src/pages/shared/i18n";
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
  win.matchMedia = (() => ({
    matches: false,
    media: "",
    onchange: null,
    addListener: () => {},
    removeListener: () => {},
    addEventListener: () => {},
    removeEventListener: () => {},
    dispatchEvent: () => false,
  })) as unknown as typeof win.matchMedia;

  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  Object.assign(win.Range.prototype, {
    getClientRects: () => Object.assign([box()], { item: () => box() }),
    getBoundingClientRect: box,
  });

  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "HTMLCanvasElement",
    "Element",
    "Node",
    "MutationObserver",
    "ResizeObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "localStorage",
    "IS_REACT_ACT_ENVIRONMENT",
    "__cmuxRailWaveClock",
  ] as const;
  const saved = keys.map((k) => [k, k in scope, scope[k]] as const);

  Object.assign(scope, {
    window: win,
    document: doc,
    navigator: win.navigator,
    HTMLElement: win.HTMLElement,
    HTMLCanvasElement: win.HTMLCanvasElement,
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
    localStorage: win.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
    __cmuxRailWaveClock: () => fakeNow,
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

function makeImmersiveState(overrides: Partial<ImmersivePayload> = {}): ImmersivePayload {
  return {
    immersive: true,
    surface: "tourBottom",
    stage: "tour",
    stageIndex: 1,
    isExpandingFromSplash: false,
    beat: 2,
    tourCounter: "2 / 4",
    tourTitle: "Tour",
    tourSubtitle: "Try a shortcut",
    tourInteractiveComplete: false,
    tourAutoAdvance: false,
    isCurrentBeatGated: true,
    nudgeToken: 0,
    isMuted: true,
    safeInsets: { top: 0, bottom: 0, left: 0, right: 0 },
    showcaseRect: { x: 0, y: 0, width: 800, height: 500 },
    memberName: "Test User",
    detectedAgentCount: 0,
    agents: [],
    launchAtLogin: false,
    accessibilityGranted: false,
    screenRecordingGranted: false,
    allPermissionsGranted: false,
    workStyle: "gui",
    density: "comfortable",
    densities: [],
    backgrounds: [],
    cues: [],
    ...overrides,
  };
}

const emptyStrings: Strings = {
  language: "en",
  t: (key: string) => key,
  format: (key: string) => key,
};

function makeRailDom(doc: Document, count = 12) {
  const rail = doc.createElement("nav");
  rail.className = "acpmux-minimap__rail";
  const list = doc.createElement("ol");
  list.className = "acpmux-minimap__list";
  for (let i = 0; i < count; i += 1) {
    const li = doc.createElement("li");
    const btn = doc.createElement("button");
    btn.dataset.tick = String(i);
    const bar = doc.createElement("span");
    bar.className = "acpmux-minimap__bar";
    const dot = doc.createElement("span");
    dot.className = "acpmux-minimap__dot";
    btn.append(bar, dot);
    li.append(btn);
    list.append(li);
  }
  rail.append(list);
  doc.body.append(rail);
  return { rail, list };
}

describe("Wave 47: hidden-tab rAF and paste-scroll guards", () => {
  test("HoverWave and ZipperWave skip hidden aim/layout reads and leave immediately on visibility hide", () => {
    const env = setupDom(true);
    const { rail, list } = makeRailDom(env.doc, 12);

    let listRectReads = 0;
    list.getBoundingClientRect = () => {
      listRectReads += 1;
      return {
        top: 100,
        left: 0,
        width: 32,
        height: 240,
        bottom: 340,
        right: 32,
        x: 0,
        y: 100,
        toJSON: () => ({}),
      } as DOMRect;
    };

    const hover = new HoverWave(
      Object.values(WAVE_SHAPES)[0]!,
      () => rail,
      () => list,
      () => 12,
      ROW_PITCH,
    );
    const zipper = new ZipperWave(
      () => rail,
      () => list,
      () => 12,
      ROW_PITCH,
    );

    // Aiming while hidden performs zero getBoundingClientRect reads and schedules zero rAFs.
    hover.aim(140);
    zipper.aim(140);
    expect(listRectReads).toBe(0);
    expect(env.getRafScheduled()).toBe(0);
    expect(rail.hasAttribute(WAVE_ATTRIBUTE)).toBe(false);

    // Visible HoverWave starts animating; hiding immediately clears data-wave and cancels its rAF without flushing rAF.
    env.setHidden(false);
    hover.aim(140);
    expect(rail.hasAttribute(WAVE_ATTRIBUTE)).toBe(true);
    expect(rail.getAttribute(WAVE_STATE_ATTRIBUTE)).toBe("moving");
    expect(env.getPendingRafCount()).toBe(1);

    env.setHidden(true);
    expect(rail.hasAttribute(WAVE_ATTRIBUTE)).toBe(false);
    expect(rail.hasAttribute(WAVE_STATE_ATTRIBUTE)).toBe(false);
    expect(env.getPendingRafCount()).toBe(0);
    for (const bar of list.querySelectorAll<HTMLElement>(".acpmux-minimap__bar")) {
      expect(bar.style.getPropertyValue(WAVE_PROPERTY)).toBe("");
    }

    // Visible ZipperWave starts animating and enters release; hiding immediately cleans up without flushing rAF.
    env.setHidden(false);
    zipper.aim(160);
    expect(rail.hasAttribute(WAVE_ATTRIBUTE)).toBe(true);
    zipper.release();
    expect(env.getPendingRafCount()).toBeGreaterThan(0);

    env.setHidden(true);
    expect(rail.hasAttribute(WAVE_ATTRIBUTE)).toBe(false);
    expect(rail.hasAttribute(WAVE_STATE_ATTRIBUTE)).toBe(false);
    expect(env.getPendingRafCount()).toBe(0);
  });

  test("TourBottomHUD skips nudge shake rAF when hidden and cancels an active shake immediately on hide", async () => {
    const env = setupDom(true);
    const { TourBottomHUD } = await import("../src/pages/onboarding/immersive/ImmersiveStageChrome");
    const container = env.doc.getElementById("root")!;
    const root: Root = createRoot(container);
    cleanups.push(() => act(() => root.unmount()));

    const renderWithToken = async (nudgeToken: number) => {
      await act(async () => {
        root.render(
          createElement(TourBottomHUD, {
            state: makeImmersiveState({ nudgeToken }),
            send: () => {},
            strings: emptyStrings,
            completedShortcuts: new Set<string>(),
            onTriggerShortcut: () => {},
          }),
        );
      });
    };

    await renderWithToken(0);
    const beforeHiddenNudge = env.getRafScheduled();
    await renderWithToken(1);
    expect(env.getRafScheduled()).toBe(beforeHiddenNudge);
    const btn = container.querySelector<HTMLButtonElement>(".imm-continue-pill");
    expect(btn?.getAttribute("data-shake")).toBe("false");

    // Visible nudge schedules shake rAF and sets data-shake="true"; hiding mid-shake cancels immediately.
    env.setHidden(false);
    await renderWithToken(2);
    expect(env.getPendingRafCount()).toBeGreaterThan(0);
    await act(async () => {
      env.flushRafs();
    });
    expect(btn?.getAttribute("data-shake")).toBe("true");

    await act(async () => {
      env.setHidden(true);
    });
    expect(btn?.getAttribute("data-shake")).toBe("false");
    expect(env.getPendingRafCount()).toBe(0);
  });

  test("ImmersiveOnboarding skips CTA hop rAF while hidden and cancels an active hop immediately on hide", async () => {
    const env = setupDom(true);
    const { ImmersiveOnboardingRoot } = await import("../src/pages/onboarding/immersive/ImmersiveOnboarding");
    const client: PageClient = {
      call: async <R,>() => ({}) as R,
      subscribe: async () => () => {},
      onDisconnect: () => () => {},
    };
    const container = env.doc.getElementById("root")!;
    const root: Root = createRoot(container);
    cleanups.push(() => act(() => root.unmount()));

    await act(async () => {
      root.render(
        createElement(ImmersiveOnboardingRoot, {
          client,
          initial: makeImmersiveState({ surface: "overlay", stage: "permissions", stageIndex: 3 }),
          strings: emptyStrings,
        }),
      );
    });

    const overlay = container.querySelector<HTMLElement>("[data-cta-hop]");
    expect(overlay).not.toBeNull();
    expect(overlay!.getAttribute("data-cta-hop")).toBe("false");

    // Clicking the backdrop while hidden schedules zero rAFs and never hops.
    const beforeHiddenClick = env.getRafScheduled();
    await act(async () => {
      overlay!.dispatchEvent(new env.win.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
    });
    expect(env.getRafScheduled()).toBe(beforeHiddenClick);
    expect(overlay!.getAttribute("data-cta-hop")).toBe("false");

    // Clicking while visible starts the hop; hiding immediately clears data-cta-hop.
    env.setHidden(false);
    await act(async () => {
      overlay!.dispatchEvent(new env.win.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
    });
    await act(async () => {
      env.flushRafs();
    });
    expect(overlay!.getAttribute("data-cta-hop")).toBe("true");

    await act(async () => {
      env.setHidden(true);
    });
    expect(overlay!.getAttribute("data-cta-hop")).toBe("false");
  });

  test("MarkdownField defers showPastedEnd scrollHeight read and scrollTop write while hidden until visible return", async () => {
    const env = setupDom(true);
    const { MarkdownField } = await import("../src/agent-session/acpmux/MarkdownField");
    const container = env.doc.getElementById("root")!;
    const root: Root = createRoot(container);
    cleanups.push(() => act(() => root.unmount()));

    let ready = false;
    let resolveReady!: () => void;
    const readyPromise = new Promise<void>((resolve) => {
      resolveReady = resolve;
    });
    let value = "";
    await act(async () => {
      root.render(
        createElement(MarkdownField, {
          value,
          onChange: (next: string) => {
            value = next;
          },
          onReady: () => {
            ready = true;
            resolveReady();
          },
        }),
      );
    });
    await act(async () => {
      await readyPromise;
    });
    expect(ready).toBe(true);

    const field = container.querySelector<HTMLElement>(".acpmux-md-field")!;
    const editorDom = container.querySelector<HTMLElement>("[contenteditable]")!;
    expect(field).not.toBeNull();
    expect(editorDom).not.toBeNull();

    let scrollHeightReads = 0;
    let scrollTopVal = 0;
    Object.defineProperty(field, "scrollHeight", {
      configurable: true,
      get: () => {
        scrollHeightReads += 1;
        return 420;
      },
    });
    Object.defineProperty(field, "scrollTop", {
      configurable: true,
      get: () => scrollTopVal,
      set: (v: number) => {
        scrollTopVal = v;
      },
    });

    const beforePasteRafs = env.getRafScheduled();
    const pasteEvent = new env.win.Event("paste", { bubbles: true, cancelable: true }) as ClipboardEvent;
    Object.defineProperty(pasteEvent, "clipboardData", {
      value: {
        getData: (type: string) => (type === "text/plain" ? "pasted line 1\npasted line 2" : ""),
        types: ["text/plain"],
        items: [],
        files: [],
      },
    });

    await act(async () => {
      editorDom.dispatchEvent(pasteEvent);
    });

    // While hidden, showPastedEnd must not schedule a suspended rAF or read scrollHeight.
    expect(env.getRafScheduled()).toBe(beforePasteRafs);
    expect(scrollHeightReads).toBe(0);
    expect(scrollTopVal).toBe(0);

    // Returning to visible schedules the scroll-to-end rAF and snaps scrollTop to scrollHeight.
    await act(async () => {
      env.setHidden(false);
    });
    expect(env.getPendingRafCount()).toBeGreaterThan(0);
    await act(async () => {
      env.flushRafs();
    });
    expect(scrollHeightReads).toBeGreaterThan(0);
    expect(scrollTopVal).toBe(420);
  });
});
