// l10n-allow-file: test fixture labels, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { act, useLayoutEffect } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { AddDeviceSheetPage } from "../src/pages/add-device/AddDeviceSheetPage";
import type { AddDeviceSnapshot } from "../src/pages/add-device/types";
import { FileSidebar } from "../src/pages/files/FileSidebar";
import type { PageClient } from "../src/pages/shared/pageClient";
import { Tree, type TreeLine } from "../src/ui/Tree";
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
      private cb: ResizeObserverCallback;
      constructor(cb: ResizeObserverCallback) {
        this.cb = cb;
      }
      observe(target: Element) {
        this.cb(
          [
            {
              target,
              contentRect: {
                width: 240,
                height: 400,
                top: 0,
                left: 0,
                bottom: 400,
                right: 240,
                x: 0,
                y: 0,
                toJSON: () => {},
              } as DOMRectReadOnly,
              borderBoxSize: [{ inlineSize: 240, blockSize: 400 }],
              contentBoxSize: [{ inlineSize: 240, blockSize: 400 }],
              devicePixelContentBoxSize: [{ inlineSize: 240, blockSize: 400 }],
            },
          ],
          this as unknown as ResizeObserver,
        );
      }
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

describe("Wave 99 zero-shift pre-paint focus and state sync", () => {
  test("Tree autoFocus focuses pre-paint when visible and replays once on visible return when mounted hidden", () => {
    const lines: TreeLine[] = [
      {
        kind: "item",
        key: "a",
        depth: 0,
        text: "alpha",
        expandable: false,
        expanded: false,
        content: <span>alpha</span>,
      },
    ];
    setHidden(true);
    const root = mountRoot();
    let treeEl: HTMLElement | null = null;
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <Tree
              label="Artifacts"
              lines={lines}
              selected="a"
              onSelect={() => {}}
              onExpand={() => {}}
              onActivate={() => {}}
            />
          </UiProvider>,
        );
      });
      treeEl = dom.window.document.querySelector('[role="tree"]');
      expect(treeEl !== null).toBe(true);
      expect(dom.window.document.activeElement === treeEl).toBe(false);
    });

    act(() => {
      setHidden(false);
    });
    expect(dom.window.document.activeElement === treeEl).toBe(true);
    act(() => {
      root.unmount();
    });

    // Visible mount: parent useLayoutEffect observes Tree already focused before passive effects run.
    let focusedDuringLayout = false;
    const ParentProbe = () => {
      useLayoutEffect(() => {
        const el = dom.window.document.querySelector('[role="tree"]');
        focusedDuringLayout = el !== null && dom.window.document.activeElement === el;
      }, []);
      return (
        <UiProvider container={rootEl()}>
          <Tree
            label="Artifacts"
            lines={lines}
            selected="a"
            onSelect={() => {}}
            onExpand={() => {}}
            onActivate={() => {}}
          />
        </UiProvider>
      );
    };
    const root2 = mountRoot();
    act(() => {
      flushSync(() => {
        root2.render(<ParentProbe />);
      });
    });
    expect(focusedDuringLayout).toBe(true);
  });

  test("FileSidebar inline new-file input focuses pre-paint and replays on visible return", async () => {
    const origRect = dom.window.HTMLElement.prototype.getBoundingClientRect;
    const origOffset = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "offsetHeight");
    const origClient = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientHeight");
    Object.defineProperty(dom.window.HTMLElement.prototype, "getBoundingClientRect", {
      configurable: true,
      value: () => ({
        width: 240,
        height: 400,
        top: 0,
        left: 0,
        bottom: 400,
        right: 240,
        x: 0,
        y: 0,
        toJSON: () => {},
      }),
    });
    Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", { configurable: true, value: 400 });
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, value: 400 });
    try {
      setHidden(true);
      const root = mountRoot();
      let input: HTMLInputElement | null = null;
      await act(async () => {
        root.render(
          <UiProvider container={rootEl()}>
            <FileSidebar
              root={{ folder: "/repo", name: "repo" }}
              homeDir="/Users/you"
              recentFolders={[]}
              draggingPath={undefined}
              rows={[{ path: "alpha.ts", name: "alpha.ts", kind: "file", depth: 0, expanded: false }]}
              rootState={undefined}
              selectedPath={undefined}
              activePath={undefined}
              width={240}
              creatingIn={{ folder: "", kind: "file" }}
              onResizeWidth={() => {}}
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
              onStartDrag={() => {}}
            />
          </UiProvider>,
        );
      });
      input = dom.window.document.querySelector<HTMLInputElement>("input.fv-tree-input");
      expect(input !== null).toBe(true);
      expect(dom.window.document.activeElement === input).toBe(false);

      act(() => {
        setHidden(false);
      });
      expect(dom.window.document.activeElement === input).toBe(true);
    } finally {
      Object.defineProperty(dom.window.HTMLElement.prototype, "getBoundingClientRect", {
        configurable: true,
        value: origRect,
      });
      if (origOffset) Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", origOffset);
      if (origClient) Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", origClient);
    }
  });

  test("AddDeviceSheetPage focuses pairing code input pre-paint and replays on visible return", async () => {
    setHidden(true);
    const snapshot: AddDeviceSnapshot = {
      screen: "enterCode",
      machineName: "TestMac",
      signedIn: true,
      invite: { kind: "idle" },
      devices: [],
    } as unknown as AddDeviceSnapshot;
    const client = {
      call: async () => snapshot,
      subscribe: async () => () => {},
    } as unknown as PageClient;
    const root = mountRoot();
    await act(async () => {
      root.render(
        <UiProvider container={rootEl()}>
          <AddDeviceSheetPage client={client} />
        </UiProvider>,
      );
      await Promise.resolve();
      await Promise.resolve();
    });
    const input = dom.window.document.querySelector("input");
    expect(input !== null).toBe(true);
    expect(dom.window.document.activeElement === input).toBe(false);

    act(() => {
      setHidden(false);
    });
    expect(dom.window.document.activeElement === input).toBe(true);
  });
});
