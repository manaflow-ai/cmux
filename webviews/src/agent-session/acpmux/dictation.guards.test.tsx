import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { UiProvider } from "../../ui/UiProvider";
import type { DictationField } from "./dictation";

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

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    SVGElement: win.SVGElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    localStorage: win.localStorage,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  const { deliverDictation } = await import("./dictation");
  await act(async () => {
    deliverDictation({ state: "idle", text: "", level: 0, cancelled: false });
  });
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

describe("useDictation capture Escape guards", () => {
  test("ignores defaultPrevented and modified Escape while dictating; cancels on plain Escape", async () => {
    const { useDictation, deliverDictation } = await import("./dictation");
    const calls: string[] = [];
    const call = async (method: string) => {
      calls.push(method);
    };
    function Harness() {
      const prompt = useRef<DictationField | null>(null);
      useDictation(prompt, call);
      return null;
    }

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness />);
    });
    await act(async () => {
      deliverDictation({ state: "listening", text: "", level: 0, cancelled: false });
    });
    calls.length = 0;

    await act(async () => {
      for (const event of [
        keyEvent("Escape", { isComposing: true }),
        keyEvent("Escape", { keyCode: 229 }),
        keyEvent("Escape", { metaKey: true }),
        keyEvent("Escape", { ctrlKey: true }),
        keyEvent("Escape", { altKey: true }),
        keyEvent("Escape", { shiftKey: true }),
      ]) {
        document.dispatchEvent(event);
        expect(event.defaultPrevented).toBe(false);
      }
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      document.dispatchEvent(prevented);
    });
    expect(calls).toEqual([]);

    const plain = keyEvent("Escape");
    await act(async () => {
      document.dispatchEvent(plain);
    });
    expect(plain.defaultPrevented).toBe(true);
    expect(calls).toEqual(["dictation.cancel"]);
  });

  test("defers Escape to a context-usage card opened after dictation starts, then cancels on the next Escape", async () => {
    const { useDictation, deliverDictation } = await import("./dictation");
    const { ContextRing } = await import("./ComposerPickers");
    const calls: string[] = [];
    const call = async (method: string) => {
      calls.push(method);
    };
    function Harness() {
      const prompt = useRef<DictationField | null>(null);
      useDictation(prompt, call);
      return (
        <UiProvider container={container!}>
          <ContextRing chat="chat-dict-card-1" used={500} size={1000} onOpenDetails={() => {}} />
        </UiProvider>
      );
    }

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness />);
    });

    // Start dictation first so useDictation registers its document capture listener before the card opens.
    await act(async () => {
      deliverDictation({ state: "listening", text: "", level: 0, cancelled: false });
    });
    calls.length = 0;

    const ring = container.querySelector<HTMLButtonElement>(".acpmux-context-ring");
    expect(ring).not.toBeNull();
    await act(async () => {
      ring?.click();
    });
    expect(ring?.getAttribute("aria-expanded")).toBe("true");

    // First Escape closes the context card without cancelling active dictation.
    await act(async () => {
      document.dispatchEvent(keyEvent("Escape"));
    });
    expect(ring?.getAttribute("aria-expanded")).toBe("false");
    expect(calls).toEqual([]);

    // Next Escape (with no open surface) cancels dictation.
    await act(async () => {
      document.dispatchEvent(keyEvent("Escape"));
    });
    expect(calls).toEqual(["dictation.cancel"]);
  });
});
