// l10n-allow-file: unit test fixtures for Wave 112 zero-shift transitions, not shipped UI.
import { afterAll, beforeEach, describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { JSDOM, VirtualConsole } from "jsdom";
import { settleReact } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const globals = globalThis as Record<string, unknown>;
const globalKeys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Node",
  "Element",
  "ResizeObserver",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "getComputedStyle",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = globalKeys.map((key) => [key, key in globals, globals[key]] as const);
class StillResizeObserver {
  observe() {}
  disconnect() {}
}
Object.assign(globals, {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Node: dom.window.Node,
  Element: dom.window.Element,
  ResizeObserver: StillResizeObserver,
  requestAnimationFrame: (run: () => void) => setTimeout(run, 0) as unknown as number,
  cancelAnimationFrame: (id: number) => clearTimeout(id),
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
});
(dom.window as unknown as { ResizeObserver: unknown }).ResizeObserver = StillResizeObserver;
const domClasses = Object.getOwnPropertyNames(dom.window).filter(
  (key) =>
    /^(HTML|SVG|CSS|Document|Event|KeyboardEvent|InputEvent|MouseEvent|PointerEvent)/.test(key) && !(key in globals),
);
for (const key of domClasses) globals[key] = (dom.window as unknown as Record<string, unknown>)[key];

const React = await import("react");
const { act } = React;
const { createRoot } = await import("react-dom/client");
const { usePullRequestAction } = await import("../src/diff-viewer/PullRequestAction");
const { useLasting } = await import("../src/ui/lasting");
const { usePresence } = await import("../src/ui/presence");

let hiddenFlag = false;
Object.defineProperty(dom.window.document, "hidden", {
  configurable: true,
  get: () => hiddenFlag,
});
Object.defineProperty(dom.window.document, "visibilityState", {
  configurable: true,
  get: () => (hiddenFlag ? "hidden" : "visible"),
});

function setPageHidden(hidden: boolean) {
  hiddenFlag = hidden;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

const SRC = resolve(import.meta.dir, "../src");
const readSrc = (rel: string) => readFileSync(resolve(SRC, rel), "utf8");

let container: HTMLDivElement;
let root: ReturnType<typeof createRoot>;

beforeEach(() => {
  setPageHidden(false);
  document.body.innerHTML = "";
  container = document.createElement("div");
  document.body.appendChild(container);
  root = createRoot(container);
});

afterAll(async () => {
  await settleReact();
  for (const [key, had, prev] of saved) {
    if (had) globals[key] = prev;
    else delete globals[key];
  }
  dom.window.close();
});

describe("Wave 112 zero-shift transitions and hidden-tab guards", () => {
  test("usePullRequestAction clears busy/error synchronously during render when source changes", async () => {
    let resolvePr!: () => void;
    const sourceA = {
      pullRequest: () =>
        new Promise<void>((res) => {
          resolvePr = res;
        }),
    };
    const sourceB = {
      pullRequest: () => Promise.resolve(),
    };
    const layoutStates: string[] = [];
    let latestAction!: ReturnType<typeof usePullRequestAction>;
    const Probe = ({ source, label }: { source: typeof sourceA; label: string }) => {
      const action = usePullRequestAction(source as never);
      latestAction = action;
      React.useLayoutEffect(() => {
        layoutStates.push(`${label}:busy=${action.busy}`);
      });
      return <div data-busy={String(action.busy)} />;
    };

    await act(async () => {
      root.render(<Probe source={sourceA} label="A" />);
    });
    await act(async () => {
      latestAction.run();
    });
    expect(latestAction.busy).toBe(true);

    layoutStates.length = 0;
    await act(async () => {
      root.render(<Probe source={sourceB} label="B" />);
    });
    // First layout commit for sourceB must already be busy=false (zero 1-frame stale spinner).
    expect(layoutStates[0]).toBe("B:busy=false");
    resolvePr();
    await act(async () => {
      root.unmount();
    });
  });

  test("useLasting resets lasting state synchronously during render when active becomes false", async () => {
    const pending: Array<() => void> = [];
    const origSetTimeout = globalThis.setTimeout;
    const origClearTimeout = globalThis.clearTimeout;
    let nextId = 1;
    const callbacks = new Map<number, () => void>();
    (globalThis as unknown as { setTimeout: unknown }).setTimeout = ((fn: () => void, ms?: number) => {
      if (ms === 20) {
        const id = nextId++;
        callbacks.set(id, fn);
        pending.push(() => {
          const cb = callbacks.get(id);
          if (cb) {
            callbacks.delete(id);
            cb();
          }
        });
        return id;
      }
      return origSetTimeout(fn, ms);
    }) as typeof setTimeout;
    (globalThis as unknown as { clearTimeout: unknown }).clearTimeout = ((id: number) => {
      if (callbacks.delete(id)) return;
      origClearTimeout(id);
    }) as typeof clearTimeout;
    try {
      const observed: boolean[] = [];
      const Probe = ({ active }: { active: boolean }) => {
        const val = useLasting(active, 20);
        observed.push(val);
        return <div data-lasting={String(val)} />;
      };
      await act(async () => {
        root.render(<Probe active={true} />);
      });
      await act(async () => {
        for (const fire of pending.splice(0)) fire();
      });
      expect(container.querySelector("[data-lasting]")?.getAttribute("data-lasting")).toBe("true");

    observed.length = 0;
    await act(async () => {
      root.render(<Probe active={false} />);
    });
      expect(observed[0]).toBe(false);
      await act(async () => {
        root.unmount();
      });
    } finally {
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
    }
  });

  test("usePresence finishes leaving immediately without background timer when page is hidden", async () => {
    let presenceState!: ReturnType<typeof usePresence>;
    const Probe = ({ shown }: { shown: boolean }) => {
      presenceState = usePresence(shown, "right");
      if (!presenceState.present) return null;
      return <div {...presenceState.props} style={{ transitionDuration: "200ms" }} />;
    };
    await act(async () => {
      root.render(<Probe shown={true} />);
    });
    expect(presenceState.present).toBe(true);

    await act(async () => {
      setPageHidden(true);
      root.render(<Probe shown={false} />);
    });
    expect(presenceState.present).toBe(false);
    await act(async () => {
      root.unmount();
    });
  });

  test("RevertControls, PageMenu, openSide, and markdown DiagramLightbox use pre-paint effects and visibility hibernation", () => {
    const revert = readSrc("diff-viewer/RevertControls.tsx");
    expect(revert).toContain("useLayoutEffect(() => {\n    generation.current += 1;");
    expect(revert).toContain("stopVis = onPageVisibilityChange");
    expect(revert).toContain("if (ended || timer !== undefined || isPageHidden()) return;");

    const pageMenu = readSrc("pages/shared/PageMenu.tsx");
    expect(pageMenu).toContain('useLayoutEffect(() => {\n    returnFocus?.setAttribute("data-popup-open", "");');

    const openSide = readSrc("ui/openSide.ts");
    expect(openSide).toContain("useLayoutEffect(() => {\n    if (!state.open || !state.deferred) return;");

    const lightbox = readSrc("pages/markdown/DiagramLightbox.tsx");
    expect(lightbox).toContain("useLayoutEffect(() => {\n    viewRef.current = view;");
  });
});
