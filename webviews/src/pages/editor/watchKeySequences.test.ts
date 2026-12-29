import { afterAll, afterEach, beforeAll, describe, expect, jest, test } from "bun:test";
import { JSDOM } from "jsdom";
import { watchEditorKeySequences } from "./keySequences";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    HTMLElement: win.HTMLElement,
    KeyboardEvent: win.KeyboardEvent,
    FocusEvent: win.FocusEvent,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(() => {
  jest.useRealTimers();
  document.body.innerHTML = "";
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("watchEditorKeySequences", () => {
  test("cancels pending timer on dispose and emits false when disposed mid-chord", () => {
    jest.useFakeTimers();
    const container = document.createElement("div");
    document.body.append(container);

    let inChord = false;
    const events: boolean[] = [];
    const watcher = watchEditorKeySequences(
      container,
      () => inChord,
      (pending) => events.push(pending),
    );

    // Enter chord mode on keydown.
    inChord = true;
    container.dispatchEvent(new window.KeyboardEvent("keydown", { key: "k", metaKey: true, bubbles: true }));
    jest.advanceTimersByTime(0);
    expect(events).toEqual([true]);

    // Queue another check, then dispose while still in chord mode.
    container.dispatchEvent(new window.KeyboardEvent("keydown", { key: "0", metaKey: true, bubbles: true }));
    watcher.dispose();
    expect(events).toEqual([true, false]);

    // Advancing timers after dispose must not emit stale chord updates.
    jest.advanceTimersByTime(10);
    expect(events).toEqual([true, false]);
  });

  test("cancels pending pre-chord check on dispose without emitting true", () => {
    jest.useFakeTimers();
    const container = document.createElement("div");
    document.body.append(container);

    const events: boolean[] = [];
    const watcher = watchEditorKeySequences(
      container,
      () => true,
      (pending) => events.push(pending),
    );

    container.dispatchEvent(new window.KeyboardEvent("keydown", { key: "k", metaKey: true, bubbles: true }));
    watcher.dispose();
    jest.advanceTimersByTime(10);
    expect(events).toEqual([]);
  });
});
