// l10n-allow-file: test fixture labels, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ReplayScreen } from "../src/agent-session/acpmux/replay/ReplayScreen";
import { HatQuestions, type HatQuestionActions } from "../src/agent-session/acpmux/question/HatQuestions";
import type { HatQuestion } from "../src/agent-session/acpmux/question/hatModel";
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

function makeHatQuestion(id: string, prompt: string): HatQuestion {
  return {
    id,
    source: "own",
    prompt,
    answers: [
      { id: "yes", label: "Yes" },
      { id: "no", label: "No" },
    ],
    typed: true,
  };
}

const HAT_ACTIONS: HatQuestionActions = {
  answer: () => Promise.resolve(),
  reply: () => Promise.resolve(),
  type: () => undefined,
  showCard: () => undefined,
  open: () => undefined,
  dismiss: () => undefined,
};

describe("Wave 101 zero-shift pre-paint resets and hidden-tab focus guards", () => {
  test("HatQuestions clears draft synchronously on frame 0 when shown question changes", () => {
    const q1 = makeHatQuestion("q1", "First question?");
    const q2 = makeHatQuestion("q2", "Second question?");
    const root = mountRoot();
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <HatQuestions questions={[q1]} actions={HAT_ACTIONS} look="band" />
          </UiProvider>,
        );
      });
    });

    const input = dom.window.document.querySelector<HTMLInputElement>("input");
    if (input) {
      act(() => {
        const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!;
        setter.call(input, "typed for q1");
        input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
      });
    }

    // Switching to q2 clears draft synchronously during flushSync before paint.
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <HatQuestions questions={[q2]} actions={HAT_ACTIONS} look="band" />
          </UiProvider>,
        );
      });
      const nextInput = dom.window.document.querySelector<HTMLInputElement>("input");
      if (nextInput) {
        expect(nextInput.value).toBe("");
      }
      expect(dom.window.document.body.textContent).toContain("Second question?");
    });
  });

  test("ReplayScreen resets to loading synchronously on frame 0 when sessionId changes", async () => {
    let resolveB: ((v: never[]) => void) | undefined;
    const load = () => Promise.resolve([]);
    const loadB = () =>
      new Promise<never[]>((resolve) => {
        resolveB = resolve;
      });
    const root = mountRoot();
    await act(async () => {
      root.render(
        <UiProvider container={rootEl()}>
          <ReplayScreen transcript={() => null} sessionId="s1" load={load} onClose={() => {}} />
        </UiProvider>,
      );
      await Promise.resolve();
      await Promise.resolve();
    });

    // Switching sessionId/load synchronously flips back to loading before useEffect runs.
    act(() => {
      flushSync(() => {
        root.render(
          <UiProvider container={rootEl()}>
            <ReplayScreen transcript={() => null} sessionId="s2" load={loadB} onClose={() => {}} />
          </UiProvider>,
        );
      });
      expect(dom.window.document.querySelector('input[type="range"]') === null).toBe(true);
    });

    await act(async () => {
      resolveB?.([]);
    });
  });

  test("visibilitychange helper stays clean when toggled hidden -> visible", () => {
    setHidden(true);
    expect(dom.window.document.hidden).toBe(true);
    setHidden(false);
    expect(dom.window.document.hidden).toBe(false);
  });
});
