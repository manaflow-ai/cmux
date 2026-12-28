import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import type { EventRecord } from "../direct";
import { ReplayScreen } from "./ReplayScreen";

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

const sampleEvents: EventRecord[] = [
  { seq: 1, at: 1_000, dir: "mux", kind: "user_message", msg: { text: "hello" } },
  {
    seq: 2,
    at: 3_000,
    dir: "in",
    kind: "session_update",
    msg: { method: "session/update", params: { update: { sessionUpdate: "tool_call", title: "Read file" } } },
  },
  { seq: 3, at: 5_000, dir: "mux", kind: "turn_result", msg: {} },
];

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  let rafId = 1;
  const raf = () => rafId++;
  const caf = () => {};
  Object.defineProperty(win, "requestAnimationFrame", { configurable: true, value: raf });
  Object.defineProperty(win, "cancelAnimationFrame", { configurable: true, value: caf });
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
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

describe("ReplayScreen keyboard shortcut guards", () => {
  test("ignores IME, defaultPrevented, Shift+Space/Arrow, and text inputs while keeping plain shortcuts", async () => {
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <ReplayScreen
          sessionId="replay-1"
          title="Demo"
          load={() => Promise.resolve(sampleEvents)}
          onClose={() => {}}
          transcript={() => (
            <div className="replay-body">
              <p className="replay-text">Transcript</p>
              <input type="text" aria-label="Filter transcript" />
            </div>
          )}
        />,
      );
    });

    const text = container.querySelector<HTMLElement>(".replay-text");
    const textInput = container.querySelector<HTMLInputElement>('input[type="text"]');
    const scrub = container.querySelector<HTMLInputElement>("input.acpmux-replay-scrub");
    const buttons = Array.from(container.querySelectorAll<HTMLButtonElement>(".acpmux-replay-controls button"));
    const playButton = buttons[1];
    expect(text).not.toBeNull();
    expect(textInput).not.toBeNull();
    expect(scrub).not.toBeNull();
    expect(playButton).not.toBeUndefined();

    const initialPlayLabel = playButton!.getAttribute("aria-label");
    expect(scrub!.value).toBe("0");

    await act(async () => {
      for (const key of [" ", "ArrowRight", "ArrowLeft", "]"]) {
        const prevented = keyEvent(key);
        prevented.preventDefault();
        text!.dispatchEvent(prevented);
        text!.dispatchEvent(keyEvent(key, { isComposing: true }));
        text!.dispatchEvent(keyEvent(key, { keyCode: 229 }));
        text!.dispatchEvent(keyEvent(key, { metaKey: true }));
        text!.dispatchEvent(keyEvent(key, { ctrlKey: true }));
        text!.dispatchEvent(keyEvent(key, { altKey: true }));
      }
      text!.dispatchEvent(keyEvent(" ", { shiftKey: true }));
      text!.dispatchEvent(keyEvent("ArrowRight", { shiftKey: true }));
      text!.dispatchEvent(keyEvent("ArrowLeft", { shiftKey: true }));
      // Text inputs inside the transcript keep Space and bracket keys.
      textInput!.dispatchEvent(keyEvent(" "));
      textInput!.dispatchEvent(keyEvent("]"));
    });
    expect(playButton!.getAttribute("aria-label")).toBe(initialPlayLabel);
    expect(scrub!.value).toBe("0");

    // Plain Space toggles play/pause and plain ArrowRight seeks forward.
    const plainSpace = keyEvent(" ");
    const plainRight = keyEvent("ArrowRight");
    await act(async () => {
      text!.dispatchEvent(plainSpace);
      text!.dispatchEvent(plainRight);
    });
    expect(plainSpace.defaultPrevented).toBe(true);
    expect(plainRight.defaultPrevented).toBe(true);
    expect(playButton!.getAttribute("aria-label")).not.toBe(initialPlayLabel);
    expect(Number(scrub!.value)).toBeGreaterThan(0);
  });
});
