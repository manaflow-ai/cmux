import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { FindPill } from "./FindPill";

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
    HTMLInputElement: win.HTMLInputElement,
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

describe("FindPill defaultPrevented and IME guards", () => {
  test("ignores defaultPrevented and IME Enter/Escape on find and replace inputs", async () => {
    let nextCount = 0;
    let closeCount = 0;
    let replaceCount = 0;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <FindPill
          query="foo"
          onQueryChange={() => {}}
          status="1 / 2"
          noMatches={false}
          canStep
          onNext={() => {
            nextCount += 1;
          }}
          onPrevious={() => {}}
          onClose={() => {
            closeCount += 1;
          }}
          labels={{ placeholder: "Find", previous: "Prev", next: "Next", close: "Close" }}
          icon={(role) => <span>{role}</span>}
          replace={{
            open: true,
            value: "bar",
            onChange: () => {},
            onReplace: () => {
              replaceCount += 1;
            },
            onReplaceAll: () => {},
            onToggle: () => {},
            labels: { field: "Replace", replace: "Replace", replaceAll: "All", toggle: "Toggle" },
          }}
        />,
      );
    });

    const findInput = container.querySelector<HTMLInputElement>("input.find-pill__field")!;
    const replaceInput = [...container.querySelectorAll<HTMLInputElement>("input")].find((el) => el !== findInput)!;
    expect(findInput).not.toBeNull();
    expect(replaceInput).toBeDefined();

    await act(async () => {
      const pFindEnter = keyEvent("Enter");
      pFindEnter.preventDefault();
      findInput.dispatchEvent(pFindEnter);

      const pFindEsc = keyEvent("Escape");
      pFindEsc.preventDefault();
      findInput.dispatchEvent(pFindEsc);

      const pReplaceEnter = keyEvent("Enter");
      pReplaceEnter.preventDefault();
      replaceInput.dispatchEvent(pReplaceEnter);

      const pReplaceEsc = keyEvent("Escape");
      pReplaceEsc.preventDefault();
      replaceInput.dispatchEvent(pReplaceEsc);
    });
    expect(nextCount).toBe(0);
    expect(closeCount).toBe(0);
    expect(replaceCount).toBe(0);

    await act(async () => {
      findInput.dispatchEvent(keyEvent("Enter"));
      replaceInput.dispatchEvent(keyEvent("Enter"));
      findInput.dispatchEvent(keyEvent("Escape"));
    });
    expect(nextCount).toBe(1);
    expect(replaceCount).toBe(1);
    expect(closeCount).toBe(1);
  });
});
