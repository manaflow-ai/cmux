import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { useEscapeStop, type EscapeStop } from "./escapeStop";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;
let latest: EscapeStop | undefined;

function Probe({ onStop }: { onStop: () => void }) {
  latest = useEscapeStop({ stoppable: true, session: "chat-1", pageEscape: false, onStop });
  return null;
}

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
  latest = undefined;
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

describe("useEscapeStop disarm keyboard guards", () => {
  test("disarms on modified or IME Escape; stays armed on bare modifiers and stops on second plain Escape", async () => {
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    let stops = 0;
    await act(async () => {
      root?.render(<Probe onStop={() => (stops += 1)} />);
    });

    const disarmingEvents: KeyboardEvent[] = [
      keyEvent("Escape", { shiftKey: true }),
      keyEvent("Escape", { metaKey: true }),
      keyEvent("Escape", { ctrlKey: true }),
      keyEvent("Escape", { altKey: true }),
      keyEvent("Escape", { isComposing: true }),
      keyEvent("Escape", { keyCode: 229 }),
    ];

    for (const event of disarmingEvents) {
      await act(async () => {
        latest?.press(false);
      });
      expect(latest?.armed).toBe(true);
      await act(async () => {
        document.dispatchEvent(event);
      });
      expect(latest?.armed).toBe(false);
    }

    // Arm, press bare modifiers (must stay armed), then press plain Escape twice to stop.
    await act(async () => {
      latest?.press(false);
    });
    expect(latest?.armed).toBe(true);
    for (const key of ["Shift", "Meta", "Control", "Alt", "CapsLock", "Process"]) {
      await act(async () => {
        document.dispatchEvent(keyEvent(key));
      });
    }
    expect(latest?.armed).toBe(true);

    await act(async () => {
      document.dispatchEvent(keyEvent("Escape"));
      latest?.press(false);
    });
    expect(stops).toBe(1);
    expect(latest?.armed).toBe(false);
  });
});
