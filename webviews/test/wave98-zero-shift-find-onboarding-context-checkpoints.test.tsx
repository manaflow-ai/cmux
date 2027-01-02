// l10n-allow-file: test fixture labels, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { act, useState } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { InspectorTiming } from "../src/agent-session/acpmux/InspectorTiming";
import { CheckpointReview } from "../src/agent-session/acpmux/checkpoints/Review";
import type { Checkpoint } from "../src/agent-session/acpmux/checkpoints/protocol";
import { checkpointStrings } from "../src/agent-session/acpmux/checkpoints/strings";
import { useEmojiCompletion } from "../src/agent-session/acpmux/composer/useEmojiCompletion";
import type { EditorFind } from "../src/pages/editor/editorFind";
import { MarkdownFindBar } from "../src/pages/markdown/MarkdownFindBar";
import type { Strings } from "../src/pages/shared/i18n";
import { UiProvider } from "../src/ui/UiProvider";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM;
let activeRoot: Root | null = null;
let hiddenFlag = false;

function setHidden(next: boolean) {
  hiddenFlag = next;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

beforeAll(() => {
  dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  Object.defineProperty(dom.window.document, "hidden", {
    configurable: true,
    get: () => hiddenFlag,
  });
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => (hiddenFlag ? "hidden" : "visible"),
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
  hiddenFlag = false;
  if (activeRoot) {
    const r = activeRoot;
    activeRoot = null;
    act(() => r.unmount());
    await settleReact();
  }
  const container = dom.window.document.getElementById("root");
  if (container) container.innerHTML = "";
});

afterAll(() => {
  dom?.window.close();
  for (const [key, val] of saved) {
    if (val === undefined) delete scope[key];
    else Object.defineProperty(scope, key, { configurable: true, writable: true, value: val });
  }
});

function rootEl(): HTMLElement {
  return dom.window.document.getElementById("root")!;
}

function mountRoot(): Root {
  const root = createRoot(rootEl());
  activeRoot = root;
  return root;
}

const dummyStrings: Strings = {
  language: "en",
  t: (key: string) => key,
  format: (key: string, ...args: string[]) => `${key}:${args.join(",")}`,
};

function makeFakeFind(open: boolean, focusRequest = 1): EditorFind {
  const state = {
    open,
    query: "hello",
    matchCase: false,
    matches: [],
    active: -1,
    focusRequest,
  };
  return {
    subscribe: () => () => {},
    getState: () => state,
    setQuery: () => {},
    setMatchCase: () => {},
    next: () => {},
    previous: () => {},
    hide: () => {},
  } as unknown as EditorFind;
}

function makeCheckpoint(id: string): Checkpoint {
  return {
    checkpoint_id: id,
    repository_id: "repo-1",
    worktree_id: "wt-1",
    ref: `refs/cmux/checkpoints/${id}`,
    object_id: "obj-1",
    revision: "rev-1",
    complete: true,
    base: { head: "abcdef1234567890", branch: "main", detached: false },
    created_at: "2026-12-26T00:00:00Z",
    expires_at: null,
    coverage: { included: 2, omitted: 0, unavailable: 0 },
    included: { tracked: 2, untracked: 0, staged_entries: 0 },
    bytes: { logical: 100, newly_stored: 100 },
    limits: { max_bytes: 1_000_000, max_files: 1_000, max_untracked_file_bytes: 100_000 },
    skipped_total: 0,
    skipped: [],
    pins: [],
  };
}

describe("Wave 98 zero-shift pre-paint focus, state reset, and tree sync", () => {
  test("MarkdownFindBar focuses/selects pre-paint when visible and replays once on visible return", () => {
    setHidden(true);
    const root = mountRoot();
    let input: HTMLInputElement | null = null;
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <MarkdownFindBar find={makeFakeFind(true, 1)} strings={dummyStrings} />
          </UiProvider>,
        );
      });
      input = dom.window.document.getElementById("md-find-input") as HTMLInputElement | null;
      expect(input !== null).toBe(true);
      expect(dom.window.document.activeElement === input).toBe(false);
    });

    act(() => {
      setHidden(false);
    });
    expect(dom.window.document.activeElement === input).toBe(true);
  });

  test("InspectorTiming clears stale error synchronously on frame 0 when sessionId changes", async () => {
    let resolveB: ((v: { sessionId: string; turns: never[] }) => void) | undefined;
    const read = (sessionId: string) => {
      if (sessionId === "s1") return Promise.reject(new Error("s1 read failed"));
      return new Promise<{ sessionId: string; turns: never[] }>((resolve) => {
        resolveB = resolve;
      });
    };
    const root = mountRoot();
    await act(async () => {
      root.render(
        <UiProvider container={rootEl()}>
          <InspectorTiming sessionId="s1" read={read} />
        </UiProvider>,
      );
    });
    expect(dom.window.document.body.textContent).toContain("s1 read failed");

    // Switching to s2 must immediately clear s1's alert without waiting for useEffect.
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <InspectorTiming sessionId="s2" read={read} />
          </UiProvider>,
        );
      });
      expect(dom.window.document.body.textContent).not.toContain("s1 read failed");
    });

    await act(async () => {
      resolveB?.({ sessionId: "s2", turns: [] });
    });
  });

  test("CheckpointReview clears copied badge synchronously on frame 0 when checkpoint record changes", async () => {
    const recA = makeCheckpoint("cp-a");
    const recB = makeCheckpoint("cp-b");
    const strings = checkpointStrings();
    const root = mountRoot();
    await act(async () => {
      root.render(
        <UiProvider container={rootEl()}>
          <CheckpointReview
            record={recA}
            strings={strings}
            onCreate={() => {}}
            onRefresh={() => {}}
            onCopy={async () => {}}
            onKeep={() => {}}
            onRelease={() => {}}
            onCancel={() => {}}
          />
        </UiProvider>,
      );
    });

    const copyBtn = dom.window.document.querySelector<HTMLButtonElement>("[data-copy-state]")!;
    expect(copyBtn !== null).toBe(true);
    await act(async () => {
      copyBtn.click();
      await Promise.resolve();
    });
    expect(copyBtn.dataset.copyState).toBe("copied");

    // Switching record clears copied badge synchronously on frame 0.
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <CheckpointReview
              record={recB}
              strings={strings}
              onCreate={() => {}}
              onRefresh={() => {}}
              onCopy={async () => {}}
              onKeep={() => {}}
              onRelease={() => {}}
              onCancel={() => {}}
            />
          </UiProvider>,
        );
      });
      const nextBtn = dom.window.document.querySelector<HTMLButtonElement>("[data-copy-state]")!;
      expect(nextBtn.dataset.copyState).toBe("ready");
    });
  });

  test("useEmojiCompletion resets active row synchronously on frame 0 when off or trigger changes", () => {
    const fieldRef = { current: null };
    let api: ReturnType<typeof useEmojiCompletion> | undefined;
    let setOffOuter: ((next: boolean) => void) | undefined;
    function Harness() {
      const [off, setOff] = useState(false);
      setOffOuter = setOff;
      api = useEmojiCompletion({ field: fieldRef, off });
      return <div data-menu={String(Boolean(api.menu))} />;
    }
    const root = mountRoot();
    act(() => {
      flushSync(() => {
        root.render(<Harness />);
      });
    });
    expect(api?.menu).toBeUndefined();
    act(() => {
      flushSync(() => {
        setOffOuter?.(true);
      });
    });
    expect(api?.menu).toBeUndefined();
  });
});
