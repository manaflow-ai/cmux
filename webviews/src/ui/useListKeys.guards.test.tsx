// l10n-allow-file: test fixture list commands, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import type { ListCommand } from "./keyStyle";
import { useListKeys } from "./useListKeys";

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

function Harness({ onCommand }: { onCommand: (cmd: ListCommand) => void }) {
  const keys = useListKeys({ style: "vim", onCommand: (cmd) => onCommand(cmd) });
  return (
    <button type="button" onKeyDown={keys}>
      List
    </button>
  );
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

describe("useListKeys IME keyCode 229 guard", () => {
  test("ignores keyCode 229 IME events and handles plain vim navigation keys", async () => {
    const commands: ListCommand[] = [];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness onCommand={(cmd) => commands.push(cmd)} />);
    });

    const list = container.querySelector<HTMLElement>("button")!;
    const ime229 = keyEvent("j", { keyCode: 229 });
    await act(async () => {
      list.dispatchEvent(ime229);
    });
    expect(ime229.defaultPrevented).toBe(false);
    expect(commands).toEqual([]);

    const plainJ = keyEvent("j");
    await act(async () => {
      list.dispatchEvent(plainJ);
    });
    expect(plainJ.defaultPrevented).toBe(true);
    expect(commands).toEqual(["list.next"]);
  });
});
