// l10n-allow-file: test fixture list rows, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { DrivenList, DrivenRow } from "./DrivenList";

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

describe("DrivenRow keyboard guards", () => {
  test("calls caller onKeyDown, ignores defaultPrevented/IME/modified Enter & Space, and activates on plain keys", async () => {
    let picks = 0;
    let callerHandled = true;
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <DrivenList kind="listbox" label="Choices">
          <DrivenRow
            kind="option"
            tabbable
            aria-selected={false}
            onKeyDown={(event) => {
              if (callerHandled && event.key === "Enter") event.preventDefault();
            }}
            onPick={() => {
              picks += 1;
            }}
          >
            Option A
          </DrivenRow>
        </DrivenList>,
      );
    });

    const row = container.querySelector<HTMLElement>("[role=option]")!;
    expect(row).toBeTruthy();

    // Caller onKeyDown calling preventDefault() suppresses onPick.
    await act(async () => {
      row.dispatchEvent(keyEvent("Enter"));
    });
    expect(picks).toBe(0);

    callerHandled = false;
    for (const key of ["Enter", " "]) {
      for (const init of [
        { isComposing: true },
        { keyCode: 229 },
        { metaKey: true },
        { ctrlKey: true },
        { altKey: true },
        { shiftKey: true },
      ]) {
        const event = keyEvent(key, init);
        await act(async () => {
          row.dispatchEvent(event);
        });
        expect(event.defaultPrevented).toBe(false);
      }
    }
    expect(picks).toBe(0);

    const plainEnter = keyEvent("Enter");
    await act(async () => {
      row.dispatchEvent(plainEnter);
    });
    expect(plainEnter.defaultPrevented).toBe(true);
    expect(picks).toBe(1);
  });
});
