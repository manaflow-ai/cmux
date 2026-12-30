import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { ActiveFileState } from "./store";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

function makeActiveFile(): ActiveFileState {
  return {
    path: "src/app.ts",
    name: "app.ts",
    text: "export const ok = true;",
    savedText: "export const ok = true;",
    hash: "h1",
    navSeq: 1,
    loadSeq: 1,
    size: 23,
    binary: false,
    readOnly: false,
    loading: false,
    saving: false,
    dirty: false,
  };
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/", pretendToBeVisual: true });
  const win = dom.window;
  class FakeResizeObserver {
    #cb: ResizeObserverCallback;
    constructor(cb: ResizeObserverCallback) {
      this.#cb = cb;
    }
    observe(target: Element) {
      this.#cb(
        [
          {
            target,
            contentRect: { width: 240, height: 400, top: 0, left: 0, right: 240, bottom: 400, x: 0, y: 0 },
            borderBoxSize: [{ inlineSize: 240, blockSize: 400 }],
            contentBoxSize: [{ inlineSize: 240, blockSize: 400 }],
            devicePixelContentBoxSize: [{ inlineSize: 240, blockSize: 400 }],
          } as unknown as ResizeObserverEntry,
        ],
        this as unknown as ResizeObserver,
      );
    }
    unobserve() {}
    disconnect() {}
  }
  (win as unknown as { ResizeObserver: unknown }).ResizeObserver = FakeResizeObserver;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    PointerEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    FocusEvent: win.FocusEvent,
    MutationObserver: win.MutationObserver,
    ResizeObserver: FakeResizeObserver,
    customElements: win.customElements,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0) as unknown as number,
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("FilesToolbar, FileSidebar, and FilesPage keyboard & drag-blur guards", () => {
  test("FilesToolbar quick-open ignores IME, defaultPrevented, and modified Escape; closes on plain Escape", async () => {
    const { FilesToolbar } = await import("./FilesToolbar");
    let closed = 0;
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <FilesToolbar
          activeFile={makeActiveFile()}
          canGoBack={false}
          canGoForward={false}
          mdMode="preview"
          wordWrap={false}
          minimap={false}
          reading={{ font: "sans", size: 15, width: "68ch" }}
          sidebarOpen={true}
          quickOpen={true}
          searchQuery=""
          searchIndex={0}
          searchHits={[]}
          recents={[]}
          onGoBack={() => {}}
          onGoForward={() => {}}
          onGoHome={() => {}}
          onSave={() => {}}
          onSetMdMode={() => {}}
          onToggleWordWrap={() => {}}
          onToggleMinimap={() => {}}
          onChangeReading={() => {}}
          onOpenInTab={() => {}}
          onCopyRelative={() => {}}
          onCopyFull={() => {}}
          onNewFile={() => {}}
          onRefresh={() => {}}
          onToggleQuickOpen={() => {}}
          onCloseQuickOpen={() => {
            closed += 1;
          }}
          onFocusHomeSearch={() => {}}
          onSearchChange={() => {}}
          onSearchKeyDown={() => {}}
          onPickHit={() => {}}
          onOpenRecent={() => {}}
          onToggleSidebar={() => {}}
        />,
      );
    });

    await act(async () => {
      document.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      document.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      document.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      document.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      document.dispatchEvent(keyEvent("Escape", { altKey: true }));
      document.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      document.dispatchEvent(prevented);
    });
    expect(closed).toBe(0);

    const plain = keyEvent("Escape");
    await act(async () => {
      document.dispatchEvent(plain);
    });
    expect(plain.defaultPrevented).toBe(true);
    expect(closed).toBe(1);
  });

  test("FileSidebar folder menu guards Escape and cancels root/resize drag on window blur", async () => {
    const { FileSidebar } = await import("./FileSidebar");
    let dragStarts = 0;
    const widths: number[] = [];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <FileSidebar
          root={{ folder: "/workspace/repo", name: "repo", remote: false }}
          homeDir="/workspace"
          recentFolders={[]}
          draggingPath={undefined}
          rows={[]}
          rootState={undefined}
          selectedPath={undefined}
          activePath={undefined}
          width={240}
          creatingIn={null}
          onResizeWidth={(w) => widths.push(w)}
          onRefresh={() => {}}
          onSelectPath={() => {}}
          onExpandDir={() => {}}
          onCollapseDir={() => {}}
          onToggleDir={() => {}}
          onOpenFile={() => {}}
          onStartCreate={() => {}}
          onCommitCreate={() => {}}
          onCancelCreate={() => {}}
          onChooseFolder={() => {}}
          onOpenFolder={() => {}}
          onStartDrag={() => {
            dragStarts += 1;
          }}
        />,
      );
    });

    const rootBtn = container.querySelector(".fv-sb-root-btn") as HTMLButtonElement;
    expect(rootBtn).toBeTruthy();

    await act(async () => {
      rootBtn.click();
    });
    expect(rootBtn.getAttribute("aria-expanded")).toBe("true");

    await act(async () => {
      window.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      window.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      window.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      window.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      window.dispatchEvent(prevented);
    });
    expect(rootBtn.getAttribute("aria-expanded")).toBe("true");

    const plain = keyEvent("Escape");
    await act(async () => {
      window.dispatchEvent(plain);
    });
    expect(plain.defaultPrevented).toBe(true);
    expect(rootBtn.getAttribute("aria-expanded")).toBe("false");

    // Start dragging root button, then blur window before moving past slop: drag must NOT fire on subsequent move.
    await act(async () => {
      rootBtn.dispatchEvent(
        new window.MouseEvent("pointerdown", { button: 0, clientX: 10, clientY: 10, bubbles: true }),
      );
      window.dispatchEvent(new window.Event("blur"));
      window.dispatchEvent(new window.MouseEvent("pointermove", { clientX: 80, clientY: 80, bubbles: true }));
    });
    expect(dragStarts).toBe(0);

    // Start resizing sidebar, then blur window: subsequent pointerup must NOT resize.
    const handle = container.querySelector(".fv-sb-resize") as HTMLDivElement;
    await act(async () => {
      handle.dispatchEvent(
        new window.MouseEvent("pointerdown", { button: 0, clientX: 240, clientY: 50, bubbles: true }),
      );
      window.dispatchEvent(new window.Event("blur"));
      window.dispatchEvent(new window.MouseEvent("pointerup", { clientX: 180, clientY: 50, bubbles: true }));
    });
    expect(widths).toEqual([]);
  });

  test("FilesPage guards Cmd+P against Shift/Alt/IME and guards home search Enter/Escape against IME and modifiers", async () => {
    const { FilesPage } = await import("./FilesPage");
    let prefetches = 0;
    const opened: string[] = [];
    const snapshot = {
      loaded: true,
      rootEpoch: 1,
      root: { folder: "/workspace/repo", name: "repo", remote: false },
      homeDir: "/workspace",
      recentFolders: [],
      draggingPath: undefined,
      rows: [],
      folders: new Map(),
      activeFile: null,
      mdMode: "preview" as const,
      recents: [],
      canGoBack: false,
      canGoForward: false,
    };
    const store = {
      subscribe: () => () => {},
      getSnapshot: () => snapshot,
      dispose: () => {},
      prefetchForSearch: () => {
        prefetches += 1;
      },
      searchEntries: () => [{ path: "src/index.ts", name: "index.ts", kind: "file" as const }],
      openFile: (path: string) => {
        opened.push(path);
      },
      goBack: () => {},
      goForward: () => {},
      goHome: () => {},
      save: () => {},
      setMdMode: () => {},
      openInTab: () => {},
      copyRelativePath: () => {},
      copyFullPath: () => {},
      refresh: () => {},
      selectPath: () => {},
      expandDir: () => {},
      collapseDir: () => {},
      toggleDir: () => {},
      createEntry: () => {},
      chooseFolder: () => {},
      openFolder: () => {},
      startDrag: () => {},
      updateText: () => {},
      revealDir: () => {},
    } as unknown as import("./store").FilesStore;
    const strings = {
      t: (key: string) => key,
      format: (key: string) => key,
    } as unknown as import("../shared/i18n").Strings;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<FilesPage store={store} strings={strings} />);
    });

    // Cmd+Shift+P, Cmd+Alt+P, Ctrl+Cmd+P, and IME Cmd+P must NOT trigger prefetch/quick-open.
    await act(async () => {
      const shiftP = keyEvent("P", { metaKey: true, shiftKey: true });
      window.dispatchEvent(shiftP);
      expect(shiftP.defaultPrevented).toBe(false);

      const altP = keyEvent("p", { metaKey: true, altKey: true });
      window.dispatchEvent(altP);
      expect(altP.defaultPrevented).toBe(false);

      const bothP = keyEvent("p", { metaKey: true, ctrlKey: true });
      window.dispatchEvent(bothP);
      expect(bothP.defaultPrevented).toBe(false);

      const imeP = keyEvent("p", { metaKey: true, isComposing: true });
      window.dispatchEvent(imeP);
      expect(imeP.defaultPrevented).toBe(false);
    });
    expect(prefetches).toBe(0);

    // Plain Cmd+P triggers prefetchForSearch and prevents default.
    const plainP = keyEvent("p", { metaKey: true });
    await act(async () => {
      window.dispatchEvent(plainP);
    });
    expect(plainP.defaultPrevented).toBe(true);
    expect(prefetches).toBeGreaterThanOrEqual(1);

    // Type into home search input and verify IME/modified Enter do not open the hit.
    const input = container.querySelector("input") as HTMLInputElement;
    expect(input).toBeTruthy();
    await act(async () => {
      const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")?.set;
      setter?.call(input, "index");
      input.dispatchEvent(new window.Event("input", { bubbles: true }));
    });

    await act(async () => {
      input.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      input.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      input.dispatchEvent(keyEvent("Enter", { metaKey: true }));
      input.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
    });
    expect(opened).toEqual([]);

    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
    });
    expect(opened).toEqual(["src/index.ts"]);
  });

  test("InlineCreatorRow ignores IME and modified Enter/Escape; commits on plain Enter and cancels on plain Escape", async () => {
    const { InlineCreatorRow } = await import("./FileSidebar");
    const committed: string[] = [];
    let cancelled = 0;
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <InlineCreatorRow
          kind="file"
          depth={0}
          onCommit={(name) => committed.push(name)}
          onCancel={() => {
            cancelled += 1;
          }}
        />,
      );
    });

    const input = container.querySelector("input.fv-tree-input") as HTMLInputElement;
    expect(input).toBeTruthy();

    await act(async () => {
      const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")?.set;
      setter?.call(input, "notes.md");
      input.dispatchEvent(new window.Event("input", { bubbles: true }));
    });

    await act(async () => {
      input.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      input.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      input.dispatchEvent(keyEvent("Enter", { metaKey: true }));
      input.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      input.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      input.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      input.dispatchEvent(keyEvent("Escape", { metaKey: true }));
    });
    expect(committed).toEqual([]);
    expect(cancelled).toBe(0);

    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
    });
    expect(committed).toEqual(["notes.md"]);
  });
});
