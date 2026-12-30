import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { focusModality, installFocusModality } from "./focusModality";

let dom: JSDOM | undefined;
let stop: (() => void) | undefined;

afterEach(() => {
  stop?.();
  stop = undefined;
  dom?.window.close();
  dom = undefined;
});

function keyEvent(win: JSDOM["window"], key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new win.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) Object.defineProperty(event, "keyCode", { value: init.keyCode });
  return event;
}

describe("focusModality IME, dead-key, and rAF cleanup guards", () => {
  test("IME Tab/Arrow does not earn focus ring, and dead/modifier/IME keys do not clear an earned ring", () => {
    dom = new JSDOM("<!doctype html><html><body><button id=a>A</button><button id=b>B</button></body></html>", {
      url: "http://localhost/",
    });
    const win = dom.window;
    const doc = win.document;
    stop = installFocusModality(doc);
    const a = doc.getElementById("a")!;
    const b = doc.getElementById("b")!;

    // IME Tab / ArrowDown must not earn keyboard modality.
    win.dispatchEvent(keyEvent(win, "Tab", { isComposing: true }));
    a.dispatchEvent(new win.FocusEvent("focusin", { bubbles: true }));
    expect(focusModality(doc)).toBe("pointer");

    win.dispatchEvent(keyEvent(win, "ArrowDown", { keyCode: 229 }));
    b.dispatchEvent(new win.FocusEvent("focusin", { bubbles: true }));
    expect(focusModality(doc)).toBe("pointer");

    // Plain Tab earns keyboard modality.
    win.dispatchEvent(keyEvent(win, "Tab"));
    a.dispatchEvent(new win.FocusEvent("focusin", { bubbles: true }));
    expect(focusModality(doc)).toBe("keyboard");

    // Non-character/dead/IME keys must not clear the earned ring.
    for (const key of ["AltGraph", "Dead", "Process", "Unidentified"]) {
      win.dispatchEvent(keyEvent(win, key));
    }
    win.dispatchEvent(keyEvent(win, "a", { isComposing: true }));
    win.dispatchEvent(keyEvent(win, "a", { keyCode: 229 }));
    expect(focusModality(doc)).toBe("keyboard");

    // A regular non-navigation key clears the ring.
    win.dispatchEvent(keyEvent(win, "a"));
    expect(focusModality(doc)).toBe("pointer");
  });

  test("cleanup cancels pending animation frames scheduled by navigation keys", () => {
    dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    const win = dom.window;
    const doc = win.document;
    const cancelled: number[] = [];
    let nextId = 10;
    win.requestAnimationFrame = () => nextId++;
    win.cancelAnimationFrame = (id: number) => cancelled.push(id);

    stop = installFocusModality(doc);
    win.dispatchEvent(keyEvent(win, "Tab"));
    stop();
    stop = undefined;

    expect(cancelled).toEqual([10]);
  });
});
