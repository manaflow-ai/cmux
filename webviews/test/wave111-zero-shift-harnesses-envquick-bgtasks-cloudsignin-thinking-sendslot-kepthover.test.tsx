// l10n-allow-file: unit test fixtures for Wave 111 zero-shift transitions, not shipped UI.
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
const { useKeptHover } = await import("../src/agent-session/acpmux/annotations/useKeptHover");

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

describe("Wave 111 zero-shift transitions and hidden-tab timer hibernation", () => {
  test("useKeptHover closes immediately on hideSoon when page is hidden instead of arming a background timer", async () => {
    const anchor = document.createElement("button");
    document.body.appendChild(anchor);
    let api!: ReturnType<typeof useKeptHover>;
    const Probe = () => {
      api = useKeptHover(anchor);
      return <div data-open={String(api.open)} />;
    };
    await act(async () => {
      root.render(<Probe />);
    });
    await act(async () => {
      api.show();
    });
    expect(container.querySelector("[data-open]")?.getAttribute("data-open")).toBe("true");

    await act(async () => {
      setPageHidden(true);
      api.hideSoon();
    });
    // Closed synchronously when hidden without waiting for CLOSE_DELAY_MS.
    expect(container.querySelector("[data-open]")?.getAttribute("data-open")).toBe("false");
    await act(async () => {
      root.unmount();
    });
  });

  test("HarnessesScreen reconciles signedIn failure state during render before paint", () => {
    const src = readSrc("agent-session/acpmux/harnesses/HarnessesScreen.tsx");
    expect(src).toContain("let staleFailure = false;");
    expect(src).toContain("if (staleFailure)");
    expect(src).not.toContain("}, [health, progress]);");
  });

  test("EnvQuickSection syncs directory rows in useLayoutEffect before paint", () => {
    const src = readSrc("agent-session/acpmux/cloudOptions/EnvQuickSection.tsx");
    expect(src).toContain(
      "useLayoutEffect(() => {\n    if (!environment || envSignature === syncedKey.current) return;",
    );
  });

  test("BackgroundTasksPanel CopyOutput derives copied from text, guards async races, and hibernates while hidden", () => {
    const src = readSrc("agent-session/acpmux/backgroundTasks/BackgroundTasksPanel.tsx");
    expect(src).toContain("const [copiedText, setCopiedText] = useState<string | null>(null);");
    expect(src).toContain("const copied = copiedText === text;");
    expect(src).toContain("if (!mounted.current || requestSeq.current !== seq) return;");
    expect(src).toContain("if (ended || timer !== undefined || isPageHidden()) return;");
  });

  test("CloudSignIn, Thinking, and SendSlotGlyph hibernate countdown timers while hidden", () => {
    const cloudSignIn = readSrc("agent-session/acpmux/conversation/CloudSignIn.tsx");
    expect(cloudSignIn).toContain("isPageHidden, onPageVisibilityChange");
    expect(cloudSignIn).toContain("stopVis = onPageVisibilityChange");

    const thinking = readSrc("agent-session/acpmux/conversation/Thinking.tsx");
    expect(thinking).toContain("if (ended || id !== undefined || isPageHidden()) return;");
    expect(thinking).toContain("stopVis = onPageVisibilityChange");

    const sendSlot = readSrc("agent-session/acpmux/composer/SendSlotGlyph.tsx");
    expect(sendSlot).toContain("function useVisibleDeadline(");
    expect(sendSlot).toContain("useVisibleDeadline(morph, MORPH_MS * 3");
    expect(sendSlot).toContain("useVisibleDeadline(playing, PULSE_MS * 2");
    expect(sendSlot).toContain("useVisibleDeadline(leaving, LEAVE_MS * 3");
  });
});
