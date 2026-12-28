import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { UiProvider } from "../../../ui/UiProvider";
import { SessionHoverContent } from "./SessionHoverCard";
import { sessionEntry } from "../sessionList";
import { SessionHoverStore, hoverInfo } from "./sessionHover";
import { SessionHoverContext } from "./sessionHoverCardModel";
import { useSessionHover } from "./useSessionHover";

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

const sampleEntry = sessionEntry({ sessionId: "sess-1", title: "Fix tests", status: "running" });
const sampleInfo = hoverInfo(sampleEntry);

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    FocusEvent: win.FocusEvent,
    KeyboardEvent: win.KeyboardEvent,
    MutationObserver: win.MutationObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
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

describe("SessionHoverCard and useSessionHover keyboard guards", () => {
  test("SessionHoverContent ignores guarded Escape and calls onEscape on plain Escape", async () => {
    let escaped = 0;
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <SessionHoverContent
          info={sampleInfo}
          onOpen={() => {}}
          onEscape={() => {
            escaped += 1;
          }}
        />,
      );
    });

    const btn = container.querySelector<HTMLButtonElement>("button.acpmux-session-hover");
    expect(btn).not.toBeNull();

    await act(async () => {
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      btn!.dispatchEvent(prevented);
      btn!.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      btn!.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      btn!.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      btn!.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      btn!.dispatchEvent(keyEvent("Escape", { altKey: true }));
      btn!.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    });
    expect(escaped).toBe(0);

    const plainEsc = keyEvent("Escape");
    await act(async () => {
      btn!.dispatchEvent(plainEsc);
    });
    expect(plainEsc.defaultPrevented).toBe(true);
    expect(escaped).toBe(1);
  });

  test("useSessionHover trigger ignores guarded Escape and ArrowDown; handles plain Escape", async () => {
    const store = new SessionHoverStore();
    store.set([sampleEntry]);

    function TriggerHarness() {
      const { trigger, card } = useSessionHover("sess-1");
      return (
        <>
          <button type="button" className="ref-chip" {...trigger}>
            Fix tests
          </button>
          {card}
        </>
      );
    }

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <UiProvider container={container!}>
          <SessionHoverContext.Provider value={{ store, open() {} }}>
            <TriggerHarness />
          </SessionHoverContext.Provider>
        </UiProvider>,
      );
    });

    const refChip = container.querySelector<HTMLButtonElement>("button.ref-chip")!;
    await act(async () => {
      refChip.focus();
      refChip.dispatchEvent(new window.FocusEvent("focusin", { bubbles: true }));
    });
    expect(refChip.hasAttribute("aria-describedby")).toBe(true);

    await act(async () => {
      for (const key of ["Escape", "ArrowDown"]) {
        const prevented = keyEvent(key);
        prevented.preventDefault();
        refChip.dispatchEvent(prevented);
        refChip.dispatchEvent(keyEvent(key, { isComposing: true }));
        refChip.dispatchEvent(keyEvent(key, { keyCode: 229 }));
        refChip.dispatchEvent(keyEvent(key, { metaKey: true }));
        refChip.dispatchEvent(keyEvent(key, { ctrlKey: true }));
        refChip.dispatchEvent(keyEvent(key, { altKey: true }));
        refChip.dispatchEvent(keyEvent(key, { shiftKey: true }));
      }
    });
    expect(refChip.hasAttribute("aria-describedby")).toBe(true);

    const plainEsc = keyEvent("Escape");
    await act(async () => {
      refChip.dispatchEvent(plainEsc);
    });
    expect(plainEsc.defaultPrevented).toBe(true);
    expect(refChip.hasAttribute("aria-describedby")).toBe(false);
  });
});
