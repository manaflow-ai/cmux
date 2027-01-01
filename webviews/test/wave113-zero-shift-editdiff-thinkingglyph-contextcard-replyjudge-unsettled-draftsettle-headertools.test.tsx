// l10n-allow-file: unit test fixtures for Wave 113 zero-shift transitions, not shipped UI.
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
  "MutationObserver",
  "requestAnimationFrame",
  "cancelAnimationFrame",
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
  MutationObserver: dom.window.MutationObserver,
  requestAnimationFrame: (run: () => void) => setTimeout(run, 0) as unknown as number,
  cancelAnimationFrame: (id: number) => clearTimeout(id),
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
const { useCacheTimeLeft } = await import("../src/agent-session/acpmux/contextCardModel");
const { useDraftWaitOver, DRAFT_SETTLE_HOLD_MS } = await import("../src/agent-session/acpmux/draftSettleHold");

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

describe("Wave 113 zero-shift transitions and hidden-tab timer hibernation", () => {
  test("useCacheTimeLeft syncs current clock during render when expiresAt changes (zero 1-frame stale countdown)", async () => {
    let clock = 10_000;
    const now = () => clock;
    const layoutReadings: (number | undefined)[] = [];

    const Probe = ({ expiresAt }: { expiresAt: number | undefined }) => {
      const left = useCacheTimeLeft(expiresAt, now);
      React.useLayoutEffect(() => {
        layoutReadings.push(left);
      });
      return <div data-left={String(left)} />;
    };

    await act(async () => {
      root.render(<Probe expiresAt={15_000} />);
    });
    expect(layoutReadings[0]).toBe(5_000);

    // Advance wall clock by 120s and switch to a fresh cache expiring at clock + 30_000.
    clock = 130_000;
    layoutReadings.length = 0;
    await act(async () => {
      root.render(<Probe expiresAt={160_000} />);
    });
    // First layout commit must already read 30_000 (not 150_000 from stale `at = 10_000`).
    expect(layoutReadings[0]).toBe(30_000);
    await act(async () => {
      root.unmount();
    });
  });

  test("useDraftWaitOver hibernates its cap timer while hidden and releases cleanly on wake", async () => {
    const origNow = Date.now;
    let fakeNow = origNow();
    Date.now = () => fakeNow;
    try {
      const reasons: string[] = [];
      const Probe = () => {
        const over = useDraftWaitOver(
          "sess-1",
          undefined,
          () => false,
          () => container,
          (by) => reasons.push(by),
        );
        return <div data-over={over ?? ""} />;
      };

      setPageHidden(true);
      await act(async () => {
        root.render(<Probe />);
      });
      fakeNow += DRAFT_SETTLE_HOLD_MS + 40;
      // Must not fire while page is hidden.
      expect(reasons).toEqual([]);

      // Waking after deadline elapsed fires cap immediately.
      await act(async () => {
        setPageHidden(false);
      });
      expect(reasons).toEqual(["cap"]);
      await act(async () => {
        root.unmount();
      });
    } finally {
      Date.now = origNow;
    }
  });

  test("EditDiff, ThinkingGlyph, replyJudge, unsettledHeights, and ChatHeaderTools use pre-paint effects and visibility hibernation", () => {
    const editDiff = readSrc("agent-session/acpmux/conversation/EditDiff.tsx");
    expect(editDiff).toContain("isPageHidden, onPageVisibilityChange");
    expect(editDiff).toContain("stopVis = onPageVisibilityChange");

    const thinkingGlyph = readSrc("agent-session/acpmux/conversation/ThinkingGlyph.tsx");
    expect(thinkingGlyph).toContain("useLayoutEffect(() => {\n    triggerRef.current = trigger;");
    expect(thinkingGlyph).toContain("useLayoutEffect(() => {\n    controls.current?.setRequest({ trigger });");

    const replyJudge = readSrc("agent-session/acpmux/conversation/replyJudge.ts");
    expect(replyJudge).toContain("onPageVisibilityChange");
    expect(replyJudge).toContain("if (ended || timer !== undefined || isPageHidden(document)) return;");

    const unsettled = readSrc("agent-session/acpmux/conversation/unsettledHeights.ts");
    expect(unsettled).toContain("if (ended || timer !== undefined || isPageHidden()) return;");

    const headerTools = readSrc("agent-session/acpmux/header/ChatHeaderTools.tsx");
    expect(headerTools).toContain("useLayoutEffect(() => {\n    if (anchoredSeq !== undefined) showRef.current();");
  });
});
