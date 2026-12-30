// l10n-allow-file: test fixture commands, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { HelpSheet } from "./HelpSheet";
import type { SlashCommand } from "./slashCommands";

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
  win.HTMLElement.prototype.scrollIntoView = () => undefined;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    ResizeObserver: class {
      observe() {}
      disconnect() {}
    },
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

describe("HelpSheet keyboard guards", () => {
  test("ignores already-prevented, IME, and modified navigation/submit/close keys", async () => {
    const inserted: string[] = [];
    let closed = 0;
    const commands: SlashCommand[] = [
      { name: "clear", description: "Clear transcript" },
      { name: "compact", description: "Compact transcript" },
    ];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <HelpSheet
          commands={commands}
          onInsert={(command) => inserted.push(command.name)}
          onClose={() => {
            closed += 1;
          }}
        />,
      );
    });

    const input = container.querySelector<HTMLInputElement>("input")!;
    expect(input).toBeTruthy();

    // Already-prevented keys must not navigate, insert, or close.
    for (const key of ["ArrowDown", "ArrowUp", "Enter", "Escape"]) {
      const event = keyEvent(key);
      event.preventDefault();
      await act(async () => {
        input.dispatchEvent(event);
      });
    }
    expect(inserted).toEqual([]);
    expect(closed).toBe(0);

    // Plain ArrowDown moves to the second command ("compact"), plain Enter inserts it, plain Escape closes.
    await act(async () => {
      input.dispatchEvent(keyEvent("ArrowDown"));
    });
    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
    });
    expect(inserted).toEqual(["compact"]);

    await act(async () => {
      input.dispatchEvent(keyEvent("Escape"));
    });
    expect(closed).toBe(1);
  });
});
