// l10n-allow-file: test fixture environment names, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { EnvironmentPicker } from "./EnvironmentPicker";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function shortcutEvent(code: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", {
    key: code.replace("Digit", ""),
    code,
    altKey: true,
    metaKey: true,
    bubbles: true,
    cancelable: true,
    ...init,
  });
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
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(0), 0) as unknown as number,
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

describe("EnvironmentPicker Alt+Cmd+digit shortcut guards", () => {
  test("ignores defaultPrevented and IME Alt+Cmd+2; picks environment on plain Alt+Cmd+2", async () => {
    const picked: string[] = [];
    const environments = [
      { id: "local", label: "This Mac", kind: "local" as const, connected: true },
      { id: "remote-1", label: "Remote", kind: "ssh" as const, connected: true },
    ];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <div className="acpmux-composer">
          <input type="text" aria-label="Prompt" className="prompt-input" />
          <EnvironmentPicker
            label="Environment"
            menu="Computer"
            value="This Mac"
            face={<span>This Mac</span>}
            environments={environments}
            current="local"
            onPick={(id) => picked.push(id)}
          />
        </div>,
      );
    });

    const input = container.querySelector<HTMLInputElement>(".prompt-input")!;
    input.focus();

    const prevented = shortcutEvent("Digit2");
    prevented.preventDefault();
    await act(async () => {
      window.dispatchEvent(prevented);
    });

    for (const init of [{ isComposing: true }, { keyCode: 229 }]) {
      const event = shortcutEvent("Digit2", init);
      await act(async () => {
        window.dispatchEvent(event);
      });
      expect(event.defaultPrevented).toBe(false);
    }
    expect(picked).toEqual([]);

    const plain = shortcutEvent("Digit2");
    await act(async () => {
      window.dispatchEvent(plain);
    });
    expect(plain.defaultPrevented).toBe(true);
    expect(picked).toEqual(["remote-1"]);
  });
});
