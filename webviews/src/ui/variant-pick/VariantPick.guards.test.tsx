import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { VariantPick } from "./VariantPick";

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
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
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

describe("VariantPick keyboard and unmount guards", () => {
  test("ignores IME/defaultPrevented Enter and handles rejection cleanly after unmount under StrictMode", async () => {
    const picks: string[] = [];
    let rejectPick!: (err: Error) => void;
    const options = [
      { id: "a", label: "Option A" },
      { id: "b", label: "Option B" },
    ];

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <VariantPick
            options={options}
            currentPick={null}
            onPick={(id) => {
              picks.push(id);
              return new Promise<void>((_resolve, reject) => {
                rejectPick = reject;
              });
            }}
          />
        </StrictMode>,
      );
    });

    const buttons = [...container.querySelectorAll<HTMLButtonElement>("button.variant-pick-button")];
    const first = buttons[0]!;
    await act(async () => {
      first.focus();
    });

    await act(async () => {
      const prevented = keyEvent("Enter");
      prevented.preventDefault();
      first.dispatchEvent(prevented);
      first.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      first.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      first.dispatchEvent(keyEvent("ArrowRight", { isComposing: true }));
    });
    expect(picks).toEqual([]);
    expect(document.activeElement).toBe(first);

    // Plain Enter picks once; same-tick second click is deduplicated
    await act(async () => {
      first.dispatchEvent(keyEvent("Enter"));
      first.click();
    });
    expect(picks).toEqual(["a"]);

    // Unmount before rejection must settle cleanly with no unhandled rejection
    await act(async () => {
      root?.unmount();
    });
    root = null;
    await act(async () => {
      rejectPick(new Error("pick failed"));
      await Promise.resolve();
    });
  });
});
