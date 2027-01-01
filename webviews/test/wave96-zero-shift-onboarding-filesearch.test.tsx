// l10n-allow-file: test fixture labels, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, jest, test } from "bun:test";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { FileSearch } from "../src/agent-session/acpmux/FileSearch";
import type { ImmersivePayload } from "../src/pages/onboarding/immersive/ImmersiveOnboarding";
import { TourTopHUD } from "../src/pages/onboarding/immersive/ImmersiveStageChrome";
import { useIdleCtaShake } from "../src/pages/onboarding/immersive/immersiveStageShared";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM;
let activeRoot: Root | null = null;

beforeAll(() => {
  dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    HTMLInputElement: dom.window.HTMLInputElement,
    HTMLButtonElement: dom.window.HTMLButtonElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    DocumentFragment: dom.window.DocumentFragment,
    ShadowRoot: dom.window.ShadowRoot,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const [key, val] of Object.entries(globals)) {
    saved.set(key, scope[key]);
    Object.defineProperty(scope, key, { configurable: true, writable: true, value: val });
  }
});

afterEach(async () => {
  jest.useRealTimers();
  if (activeRoot) {
    const r = activeRoot;
    activeRoot = null;
    act(() => r.unmount());
    await settleReact();
  }
  const mount = dom.window.document.getElementById("root");
  if (mount) mount.innerHTML = "";
});

afterAll(() => {
  for (const [key, val] of saved) {
    if (val !== undefined) Object.defineProperty(scope, key, { configurable: true, writable: true, value: val });
    else delete scope[key];
  }
  dom.window.close();
});

function makeImmersiveState(beat: number, title: string): ImmersivePayload {
  return {
    immersive: true,
    surface: "overlay",
    stageIndex: 1,
    stageCount: 7,
    beat,
    beatCount: 4,
    tourCounter: `${beat + 1} / 4`,
    tourTitle: title,
    tourSubtitle: `Subtitle ${beat}`,
    nudgeToken: 0,
    muted: false,
    stages: [],
  } as unknown as ImmersivePayload;
}

describe("Wave 96: zero-shift onboarding transitions and FileSearch layout scroll", () => {
  test("TourTopHUD mounts outgoing beat crossfade copy synchronously on frame 0 when beat changes", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    const strings = { language: "en", t: (key: string) => key, format: (key: string) => key };

    act(() => {
      activeRoot!.render(<TourTopHUD state={makeImmersiveState(0, "First beat")} send={() => {}} strings={strings} />);
    });
    expect(mount.querySelectorAll(".imm-glass-out").length).toBe(0);

    // Advance beat via flushSync: outgoing .imm-glass-out elements must already be in the DOM on frame 0.
    flushSync(() => {
      activeRoot!.render(<TourTopHUD state={makeImmersiveState(1, "Second beat")} send={() => {}} strings={strings} />);
    });
    const outgoing = mount.querySelectorAll(".imm-glass-out");
    expect(outgoing.length).toBe(3);
    expect(outgoing[0]?.textContent).toBe("1 / 4");
  });

  test("useIdleCtaShake clears shaking synchronously during render when disabled", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    const timers = new Map<number, () => void>();
    const rafs = new Map<number, () => void>();
    let nextId = 1;
    const origSetTimeout = dom.window.setTimeout;
    const origClearTimeout = dom.window.clearTimeout;
    const origRaf = dom.window.requestAnimationFrame;
    const origCancelRaf = dom.window.cancelAnimationFrame;

    dom.window.setTimeout = ((fn: () => void) => {
      const id = nextId++;
      timers.set(id, fn);
      return id as unknown as ReturnType<typeof setTimeout>;
    }) as typeof setTimeout;
    dom.window.clearTimeout = ((id: number) => {
      timers.delete(id);
    }) as typeof clearTimeout;
    dom.window.requestAnimationFrame = ((fn: FrameRequestCallback) => {
      const id = nextId++;
      rafs.set(id, () => fn(0));
      return id;
    }) as typeof requestAnimationFrame;
    dom.window.cancelAnimationFrame = ((id: number) => {
      rafs.delete(id);
    }) as typeof cancelAnimationFrame;

    function Probe({ enabled }: { enabled: boolean }) {
      const shaking = useIdleCtaShake(enabled, "stage-0");
      return <div data-shaking={shaking ? "yes" : "no"} />;
    }

    try {
      act(() => {
        activeRoot!.render(<Probe enabled={true} />);
      });
      expect(mount.querySelector("[data-shaking]")?.getAttribute("data-shaking")).toBe("no");

      // Fire the initial idle wait timer and its rAF to enter shaking state.
      act(() => {
        const pendingTimers = Array.from(timers.values());
        timers.clear();
        for (const fn of pendingTimers) fn();
        const pendingRafs = Array.from(rafs.values());
        rafs.clear();
        for (const fn of pendingRafs) fn();
      });
      expect(mount.querySelector("[data-shaking]")?.getAttribute("data-shaking")).toBe("yes");

      // Disabling clears shaking synchronously inside flushSync (zero residual shake frame).
      flushSync(() => {
        activeRoot!.render(<Probe enabled={false} />);
      });
      expect(mount.querySelector("[data-shaking]")?.getAttribute("data-shaking")).toBe("no");
    } finally {
      dom.window.setTimeout = origSetTimeout;
      dom.window.clearTimeout = origClearTimeout;
      dom.window.requestAnimationFrame = origRaf;
      dom.window.cancelAnimationFrame = origCancelRaf;
    }
  });

  test("FileSearch scrolls active row into view pre-paint on keyboard step", async () => {
    jest.useFakeTimers();
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    const scrolled: string[] = [];
    const origScroll = dom.window.HTMLElement.prototype.scrollIntoView;
    dom.window.HTMLElement.prototype.scrollIntoView = function () {
      scrolled.push(this.id);
    };

    try {
      await act(async () => {
        activeRoot!.render(
          <FileSearch
            debounceMs={0}
            search={async () => ({
              root: "/repo",
              results: [
                { path: "src/a.ts", matches: [] },
                { path: "src/b.ts", matches: [] },
              ],
            })}
            onPick={() => {}}
            onClose={() => {}}
          />,
        );
      });
      const input = mount.querySelector<HTMLInputElement>("input[role=combobox]")!;
      await act(async () => {
        const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!;
        setter.call(input, "src");
        input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
      });
      await act(async () => {
        jest.runAllTimers();
        await Promise.resolve();
      });
      expect(mount.querySelectorAll('[role="option"]').length).toBe(2);
      scrolled.length = 0;

      // ArrowDown updates active selection and scrolls the newly active option pre-paint inside flushSync.
      flushSync(() => {
        input.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true }));
      });
      expect(scrolled.some((id) => id.endsWith("-1"))).toBe(true);
    } finally {
      dom.window.HTMLElement.prototype.scrollIntoView = origScroll;
    }
  });
});
