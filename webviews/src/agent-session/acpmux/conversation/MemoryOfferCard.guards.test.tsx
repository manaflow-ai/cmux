import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { MemoryOfferCard } from "./MemoryOfferCard";
import type { MemoryOffer } from "./memoryInbox";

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

describe("MemoryOfferCard keyboard guards", () => {
  test("ignores defaultPrevented and Shift+Arrow/Enter/Delete/Backspace; accepts on plain Enter and dismisses on plain Delete", async () => {
    const resolved: Array<{ accept: string[]; dismiss: string[] }> = [];
    const offer: MemoryOffer = {
      offerId: "offer-1",
      file: "CLAUDE.md",
      facts: ["Always run bun test", "Prefer small PRs"],
      heading: null,
      created: false,
      accepted: [],
      dismissed: [],
    };
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <MemoryOfferCard offer={offer} onResolve={(accept, dismiss) => resolved.push({ accept, dismiss })} />,
      );
    });

    const lines = Array.from(container.querySelectorAll<HTMLElement>("[data-fact-line]"));
    expect(lines.length).toBe(2);
    lines[0]!.focus();

    await act(async () => {
      for (const key of ["Enter", "Delete", "Backspace", "ArrowDown", "ArrowUp", "a", "d"]) {
        const prevented = keyEvent(key);
        prevented.preventDefault();
        lines[0]!.dispatchEvent(prevented);
      }
      lines[0]!.dispatchEvent(keyEvent("ArrowDown", { shiftKey: true }));
      lines[0]!.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      lines[0]!.dispatchEvent(keyEvent("Delete", { shiftKey: true }));
      lines[0]!.dispatchEvent(keyEvent("Backspace", { shiftKey: true }));
    });
    expect(resolved).toEqual([]);
    expect(document.activeElement).toBe(lines[0]);

    // Plain ArrowDown moves focus to second fact; plain Delete dismisses it.
    const plainDown = keyEvent("ArrowDown");
    await act(async () => {
      lines[0]!.dispatchEvent(plainDown);
    });
    expect(plainDown.defaultPrevented).toBe(true);
    expect(document.activeElement).toBe(lines[1]);

    const plainDelete = keyEvent("Delete");
    await act(async () => {
      lines[1]!.dispatchEvent(plainDelete);
    });
    expect(plainDelete.defaultPrevented).toBe(true);
    expect(resolved).toEqual([{ accept: [], dismiss: ["Prefer small PRs"] }]);
  });
});
