import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const virtualConsole = new VirtualConsole();
virtualConsole.on("jsdomError", () => {});
const dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
  url: "http://localhost/",
  virtualConsole,
});
const scope = globalThis as unknown as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "HTMLElement",
  "HTMLDivElement",
  "HTMLButtonElement",
  "HTMLInputElement",
  "SVGElement",
  "Element",
  "Node",
  "Document",
  "ShadowRoot",
  "Event",
  "MouseEvent",
  "KeyboardEvent",
  "CustomEvent",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);

class NoopResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

scope.window = dom.window;
scope.document = dom.window.document;
scope.HTMLElement = dom.window.HTMLElement;
scope.HTMLDivElement = dom.window.HTMLDivElement;
scope.HTMLButtonElement = dom.window.HTMLButtonElement;
scope.HTMLInputElement = dom.window.HTMLInputElement;
scope.SVGElement = dom.window.SVGElement;
scope.Element = dom.window.Element;
scope.Node = dom.window.Node;
scope.Document = dom.window.Document;
scope.ShadowRoot = dom.window.ShadowRoot;
scope.Event = dom.window.Event;
scope.MouseEvent = dom.window.MouseEvent;
scope.KeyboardEvent = dom.window.KeyboardEvent;
scope.CustomEvent = dom.window.CustomEvent;
scope.MutationObserver = dom.window.MutationObserver;
scope.ResizeObserver = NoopResizeObserver;
scope.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
scope.requestAnimationFrame = (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 16) as unknown as number;
scope.cancelAnimationFrame = (id: number) => clearTimeout(id);
scope.navigator = dom.window.navigator;
scope.IS_REACT_ACT_ENVIRONMENT = true;

const { OutlineRail } = await import("../src/pages/markdown/OutlineRail");
const { SlackConnectionRow } = await import("../src/pages/settings/components/SlackAccountsCard");

let root: Root | null = null;
let container: HTMLDivElement | null = null;
let hiddenValue = false;

Object.defineProperty(dom.window.document, "hidden", {
  configurable: true,
  get: () => hiddenValue,
});
Object.defineProperty(dom.window.document, "visibilityState", {
  configurable: true,
  get: () => (hiddenValue ? "hidden" : "visible"),
});

function setHidden(next: boolean) {
  hiddenValue = next;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

function mount(): { root: Root; container: HTMLDivElement } {
  container = dom.window.document.createElement("div");
  dom.window.document.body.appendChild(container);
  root = createRoot(container);
  return { root, container };
}

afterEach(() => {
  setHidden(false);
  if (root) {
    act(() => {
      flushSync(() => root!.unmount());
    });
    root = null;
  }
  container?.remove();
  container = null;
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

describe("Wave 115 zero-shift transitions", () => {
  test("OutlineRail focuses current heading pre-paint on keyboard pin and defers while hidden", () => {
    const snapshot = {
      headings: [
        { level: 1, text: "Intro", slug: "intro" },
        { level: 2, text: "Details", slug: "details" },
      ],
      active: 1,
      from: null,
    };
    const outline = {
      subscribe: () => () => {},
      getState: () => snapshot,
      attach: () => () => {},
      go: () => {},
    };
    const strings = { t: (k: string) => k };

    const mounted = mount();
    act(() => {
      flushSync(() => {
        mounted.root.render(<OutlineRail outline={outline as never} strings={strings as never} />);
      });
    });

    const railBtn = mounted.container.querySelector<HTMLButtonElement>(".md-outline-rail");
    expect(railBtn).not.toBeNull();

    // Keyboard open (detail === 0) on visible document focuses active heading synchronously in useLayoutEffect
    act(() => {
      flushSync(() => {
        railBtn!.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, detail: 0 }));
      });
    });
    const activeHeading = mounted.container.querySelector<HTMLButtonElement>('[aria-current="location"]');
    expect(activeHeading).not.toBeNull();
    expect(dom.window.document.activeElement).toBe(activeHeading);

    // Close and re-test while document is hidden: focus must defer until visible
    act(() => {
      flushSync(() => {
        railBtn!.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, detail: 1 }));
      });
    });
    railBtn!.focus();
    act(() => {
      setHidden(true);
      flushSync(() => {
        railBtn!.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, detail: 0 }));
      });
    });
    expect(dom.window.document.activeElement).not.toBe(activeHeading);
    act(() => {
      setHidden(false);
    });
    expect(dom.window.document.activeElement).toBe(activeHeading);
  });

  test("SlackConnectionRow clears bot token synchronously when entering awaiting phase", () => {
    const mounted = mount();
    const baseProps = {
      cmuxSignedOut: false,
      createOwnBot: () => {},
      openTokenPage: () => {},
      connect: () => {},
      disconnect: () => {},
      refresh: () => {},
    };
    const idleState = { phase: "ready" as const, teams: [], error: null, confirmed: false };
    const awaitingState = { phase: "awaiting" as const, teams: [], error: null, confirmed: false };

    act(() => {
      flushSync(() => {
        mounted.root.render(<SlackConnectionRow {...baseProps} state={idleState} />);
      });
    });
    const toggle = mounted.container.querySelector<HTMLButtonElement>('[data-slack-action="own-bot"]');
    expect(toggle).not.toBeNull();
    act(() => {
      flushSync(() => {
        toggle!.click();
      });
    });
    const tokenInput = mounted.container.querySelector<HTMLInputElement>('input[type="password"]');
    expect(tokenInput).not.toBeNull();

    // Enter a token, then transition to awaiting and back to idle synchronously
    const nativeValueSetter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")?.set;
    act(() => {
      flushSync(() => {
        nativeValueSetter?.call(tokenInput, "xoxe.xoxp-secret-token");
        tokenInput!.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
      });
    });
    expect(tokenInput!.value).toBe("xoxe.xoxp-secret-token");

    act(() => {
      flushSync(() => {
        mounted.root.render(<SlackConnectionRow {...baseProps} state={awaitingState} />);
      });
    });
    act(() => {
      flushSync(() => {
        mounted.root.render(<SlackConnectionRow {...baseProps} state={idleState} />);
      });
    });
    const reopenedTokenInput = mounted.container.querySelector<HTMLInputElement>('input[type="password"]');
    expect(reopenedTokenInput?.value).toBe("");
  });

  test("Wave 115 source invariants remove post-paint state resets and focus effects", () => {
    const read = (rel: string) => readFileSync(resolve(import.meta.dir, "..", rel), "utf8");

    const models = read("src/pages/settings/components/ModelsCard.tsx");
    expect(models).not.toContain("if (addingStack && !hasAddingStack) setAddingStack(null);");
    expect(models).toContain("const activeAddingStack = hasAddingStack ? addingStack : null;");

    const slack = read("src/pages/settings/components/SlackAccountsCard.tsx");
    expect(slack).not.toContain('if (waiting) setToken("");\n  }, [waiting]);');

    const hostCards = read("src/pages/settings/components/HostCards.tsx");
    expect(hostCards).not.toContain("if (ownCount === 0) return setUsage(null);");
    expect(hostCards).toContain("if (ownCount === 0 && usage !== null)");

    const shelf = read("src/pages/settings/components/BackgroundShelf.tsx");
    expect(shelf).toContain("lastWrittenRecentsRef");
    expect(shelf).toContain("if (recents !== storedRecents)");

    const outline = read("src/pages/markdown/OutlineRail.tsx");
    expect(outline).toContain('useLayoutEffect(() => {\n    if (!focusList || open !== "pinned") return;');
    expect(outline).not.toContain("let active = true");

    const emoji = read("src/agent-session/acpmux/composer/useEmojiCompletion.tsx");
    expect(emoji).not.toContain("useEffect(() => setActive(undefined), [key]);");
    expect(emoji).toContain("activeSelection.key === key ? activeSelection.item : undefined");

    const composerCtx = read("src/agent-session/acpmux/ComposerContext.tsx");
    expect(composerCtx).not.toContain("if (!closeOnTrustAsk || !open) return;");
    expect(composerCtx).toContain("if (closeOnTrustAsk && open)");
    expect(composerCtx).toContain("useLayoutEffect(() => {\n    if (!addingExtra) return;");
    expect(composerCtx).not.toContain("let active = true");
  });
});
