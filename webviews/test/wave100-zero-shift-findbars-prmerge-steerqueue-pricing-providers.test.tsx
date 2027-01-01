// l10n-allow-file: test fixture labels, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ChatFindBar } from "../src/agent-session/acpmux/conversation/ChatFindBar";
import type { FindBarState } from "../src/agent-session/acpmux/conversation/chatFind";
import { PullRequestMerge } from "../src/agent-session/acpmux/header/PullRequestMerge";
import type { PullRequestOps } from "../src/agent-session/acpmux/header/pullRequestOps";
import { SteerQueue } from "../src/agent-session/acpmux/steerQueue/SteerQueue";
import { FindBar } from "../src/find/FindBar";
import type { DiffFindController } from "../src/find/useDiffFind";
import { CloudPricingSheetPage } from "../src/pages/cloud-pricing/CloudPricingSheetPage";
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

describe("Wave 100 zero-shift pre-paint focus across FindBar, ChatFindBar, PullRequestMerge, SteerQueue, CloudPricingSheetPage", () => {
  test("FindBar focuses/selects pre-paint and replays once on visible return when opened hidden", () => {
    const controller = {
      matches: [],
      activeIndex: -1,
      setQuery: () => {},
      goToNext: () => {},
      goToPrevious: () => {},
      closeFind: () => {},
      findBarRef: () => {},
    } as unknown as DiffFindController;
    setHidden(true);
    const root = mountRoot();
    let input: HTMLInputElement | null = null;
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <FindBar controller={controller} label={(k) => k} query="needle" requestToken={1} />
          </UiProvider>,
        );
      });
      input = dom.window.document.querySelector("input");
      expect(input !== null).toBe(true);
      expect(dom.window.document.activeElement === input).toBe(false);
    });

    act(() => {
      setHidden(false);
    });
    expect(dom.window.document.activeElement === input).toBe(true);
  });

  test("ChatFindBar focuses/selects pre-paint and replays once on visible return when mounted hidden", () => {
    const find = {
      open: true,
      query: "abc",
      matches: [],
      active: -1,
      pending: false,
      focusRequest: 1,
      matchCase: false,
      setQuery: () => {},
      setMatchCase: () => {},
      next: () => {},
      previous: () => {},
      hide: () => {},
    } as unknown as FindBarState;
    setHidden(true);
    const root = mountRoot();
    let input: HTMLInputElement | null = null;
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <ChatFindBar find={find} />
          </UiProvider>,
        );
      });
      input = dom.window.document.querySelector("input");
      expect(input !== null).toBe(true);
      expect(dom.window.document.activeElement === input).toBe(false);
    });

    act(() => {
      setHidden(false);
    });
    expect(dom.window.document.activeElement === input).toBe(true);
  });

  test("PullRequestMerge moves focus to [data-focus-next] pre-paint and replays on visible return", () => {
    const makeOps = (step: "idle" | "confirm"): PullRequestOps =>
      ({
        merging: { step },
        start: step === "idle" ? () => {} : undefined,
        confirm: step === "confirm" ? () => {} : undefined,
        cancel: step === "confirm" ? () => {} : undefined,
        question: step === "confirm" ? "Merge pull request?" : undefined,
        messages: [],
      }) as unknown as PullRequestOps;
    setHidden(true);
    const root = mountRoot();
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <PullRequestMerge ops={makeOps("idle")} />
          </UiProvider>,
        );
      });
    });

    let nextFocusBtn: HTMLElement | null = null;
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <PullRequestMerge ops={makeOps("confirm")} />
          </UiProvider>,
        );
      });
      nextFocusBtn = dom.window.document.querySelector<HTMLElement>("[data-focus-next]");
      expect(nextFocusBtn !== null).toBe(true);
      expect(dom.window.document.activeElement === nextFocusBtn).toBe(false);
    });

    act(() => {
      setHidden(false);
    });
    expect(dom.window.document.activeElement === nextFocusBtn).toBe(true);
  });

  test("SteerQueue focuses steer input pre-paint and replays on visible return", () => {
    setHidden(true);
    const root = mountRoot();
    let input: HTMLInputElement | null = null;
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <SteerQueue
              items={[]}
              now={1_700_000_000_000}
              actions={{
                steer: async () => {},
                stop: async () => {},
                fork: async () => {},
                open: async () => {},
                redirect: async () => {},
              }}
              onClose={() => {}}
            />
          </UiProvider>,
        );
      });
      input = dom.window.document.querySelector("input");
      expect(input !== null).toBe(true);
      expect(dom.window.document.activeElement === input).toBe(false);
    });

    act(() => {
      setHidden(false);
    });
    expect(dom.window.document.activeElement === input).toBe(true);
  });

  test("CloudPricingSheetPage focuses primary button pre-paint and replays on visible return", () => {
    setHidden(true);
    const root = mountRoot();
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <CloudPricingSheetPage client={null} />
          </UiProvider>,
        );
      });
      expect(dom.window.document.activeElement?.tagName).not.toBe("BUTTON");
    });

    act(() => {
      setHidden(false);
    });
    expect(dom.window.document.activeElement?.tagName).toBe("BUTTON");
  });
});
