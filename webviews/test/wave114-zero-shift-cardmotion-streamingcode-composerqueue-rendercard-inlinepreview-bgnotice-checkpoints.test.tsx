// l10n-allow-file: unit test fixtures for Wave 114 zero-shift transitions, not shipped UI.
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
const { useLeavingCard, useLoadedFrame } = await import("../src/agent-session/acpmux/computerUse/cardMotion");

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

describe("Wave 114 zero-shift transitions and hidden-tab guards", () => {
  test("useLeavingCard clears immediately when hidden without invoking getAnimations", async () => {
    let getAnimCalls = 0;
    const host = document.createElement("div");
    (host as unknown as { getAnimations: () => unknown[] }).getAnimations = () => {
      getAnimCalls += 1;
      return [{ finished: new Promise(() => {}) }];
    };
    document.body.appendChild(host);

    let latest!: ReturnType<typeof useLeavingCard<string>>;
    const Probe = ({ value }: { value: string | null }) => {
      latest = useLeavingCard(value, host);
      return <div data-card={latest.card ?? ""} data-leaving={String(latest.leaving)} />;
    };

    await act(async () => {
      root.render(<Probe value="card-1" />);
    });
    expect(latest.card).toBe("card-1");

    await act(async () => {
      setPageHidden(true);
      root.render(<Probe value={null} />);
    });
    expect(latest.card).toBeNull();
    expect(getAnimCalls).toBe(0);
    await act(async () => {
      root.unmount();
    });
  });

  test("useLeavingCard completes mid-exit when page hides so no stale card stays mounted", async () => {
    const host = document.createElement("div");
    (host as unknown as { getAnimations: () => unknown[] }).getAnimations = () => [{ finished: new Promise(() => {}) }];
    document.body.appendChild(host);

    let latest!: ReturnType<typeof useLeavingCard<string>>;
    const Probe = ({ value }: { value: string | null }) => {
      latest = useLeavingCard(value, host);
      return <div data-card={latest.card ?? ""} />;
    };

    await act(async () => {
      root.render(<Probe value="card-2" />);
    });
    await act(async () => {
      root.render(<Probe value={null} />);
    });
    expect(latest.leaving).toBe(true);

    await act(async () => {
      setPageHidden(true);
    });
    expect(latest.card).toBeNull();
    expect(latest.leaving).toBe(false);
    await act(async () => {
      root.unmount();
    });
  });

  test("useLoadedFrame clears synchronously when src becomes undefined", async () => {
    let latest: string | undefined;
    const Probe = ({ src }: { src: string | undefined }) => {
      latest = useLoadedFrame(src);
      return <div data-src={latest ?? ""} />;
    };

    await act(async () => {
      root.render(<Probe src="data:image/png;base64,AAA" />);
    });
    expect(latest).toBe("data:image/png;base64,AAA");

    await act(async () => {
      root.render(<Probe src={undefined} />);
    });
    expect(latest).toBeUndefined();
    await act(async () => {
      root.unmount();
    });
  });

  test("useLoadedFrame applies a completing frame even when a newer frame arrived before decode finished, and ignores decodes after clear", async () => {
    const resolvers = new Map<string, () => void>();
    const prevImage = (globalThis as Record<string, unknown>).Image;
    class FakeImage {
      src = "";
      decode() {
        return new Promise<void>((resolve) => {
          resolvers.set(this.src, resolve);
        });
      }
    }
    (globalThis as Record<string, unknown>).Image = FakeImage;
    try {
      let latest: string | undefined;
      const Probe = ({ src }: { src: string | undefined }) => {
        latest = useLoadedFrame(src);
        return <div data-src={latest ?? ""} />;
      };

      await act(async () => {
        root.render(<Probe src="frame-0" />);
      });
      expect(latest).toBe("frame-0");

      // Frame 1 starts decoding, then Frame 2 arrives before Frame 1 finishes.
      await act(async () => {
        root.render(<Probe src="frame-1" />);
      });
      await act(async () => {
        root.render(<Probe src="frame-2" />);
      });
      expect(latest).toBe("frame-0");

      // Frame 1 completes before Frame 2: live preview must advance instead of stalling on frame-0.
      await act(async () => {
        resolvers.get("frame-1")?.();
        await Promise.resolve();
      });
      expect(latest).toBe("frame-1");

      // Frame 2 completes later and advances to frame-2.
      await act(async () => {
        resolvers.get("frame-2")?.();
        await Promise.resolve();
      });
      expect(latest).toBe("frame-2");

      // Frame 3 starts decoding, then stream clears; Frame 3 completing later must not resurrect a stale frame.
      await act(async () => {
        root.render(<Probe src="frame-3" />);
      });
      await act(async () => {
        root.render(<Probe src={undefined} />);
      });
      expect(latest).toBeUndefined();
      await act(async () => {
        resolvers.get("frame-3")?.();
        await Promise.resolve();
      });
      expect(latest).toBeUndefined();
      await act(async () => {
        root.unmount();
      });
    } finally {
      if (prevImage === undefined) delete (globalThis as Record<string, unknown>).Image;
      else (globalThis as Record<string, unknown>).Image = prevImage;
    }
  });

  test("StreamingCode, ComposerQueue, RenderCard, InlinePreview, backgroundNotice, and checkpoints controller use pre-paint effects and visibility guards", () => {
    const streaming = readSrc("agent-session/acpmux/conversation/StreamingCode.tsx");
    expect(streaming).toContain("isPageHidden, onPageVisibilityChange");
    expect(streaming).toContain("if (isAgentMotionOff() || isPageHidden(document))");

    const queue = readSrc("agent-session/acpmux/ComposerQueue.tsx");
    expect(queue).toContain("useLayoutEffect(() => {\n    setLeaving((current) => {");
    expect(queue).not.toContain("setEditInitial(undefined);\n      setEditInitial(undefined);");

    const renderCard = readSrc("agent-session/acpmux/conversation/RenderCard.tsx");
    expect(renderCard).toContain("useLayoutEffect(() => {\n    openSeqRef.current += 1;");

    const inlinePreview = readSrc("agent-session/acpmux/conversation/InlinePreview.tsx");
    expect(inlinePreview).toContain("useLayoutEffect(() => onHeight(height), [onHeight, height]);");
    expect(inlinePreview).toContain("useLayoutEffect(() => {\n    if (reported !== undefined) onHeight(reported);");

    const bgNotice = readSrc("agent-session/acpmux/conversation/backgroundNotice.ts");
    expect(bgNotice).toContain("useLayoutEffect(() => {\n    session.current = sessionId;");
    expect(bgNotice).toContain("if (ended || timer !== undefined || isPageHidden()) return;");

    const checkpoints = readSrc("agent-session/acpmux/checkpoints/controller.tsx");
    expect(checkpoints).toContain("useLayoutEffect(() => {\n    client.select(currentTarget);");
  });
});
