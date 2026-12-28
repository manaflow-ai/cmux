import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { PointerEvent as ReactPointerEvent } from "react";
import { startRailDrag } from "./railReorder";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

function pointerEvent(type: string, clientX: number, pointerId = 1) {
  const event = new window.MouseEvent(type, { bubbles: true, cancelable: true, clientX, clientY: 10 });
  Object.defineProperty(event, "pointerId", { value: pointerId });
  return event;
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  let rafId = 0;
  win.requestAnimationFrame = () => ++rafId;
  win.cancelAnimationFrame = () => {};
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(() => {
  document.body.innerHTML = "";
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("startRailDrag capture Escape guards", () => {
  test("ignores defaultPrevented, IME, and modified Escape while lifted; cancels on plain Escape", () => {
    const rail = document.createElement("div");
    const tabA = document.createElement("button");
    tabA.dataset.tabKey = "a";
    tabA.setAttribute("data-movable", "");
    const tabB = document.createElement("button");
    tabB.dataset.tabKey = "b";
    tabB.setAttribute("data-movable", "");
    rail.append(tabA, tabB);
    document.body.append(rail);

    rail.getBoundingClientRect = () => ({
      left: 0,
      top: 0,
      width: 200,
      height: 32,
      right: 200,
      bottom: 32,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    tabA.getBoundingClientRect = () => ({
      left: 0,
      top: 0,
      width: 80,
      height: 32,
      right: 80,
      bottom: 32,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    tabB.getBoundingClientRect = () => ({
      left: 88,
      top: 0,
      width: 80,
      height: 32,
      right: 168,
      bottom: 32,
      x: 88,
      y: 0,
      toJSON: () => ({}),
    });

    const drops: Array<[string, number]> = [];
    startRailDrag(
      {
        button: 0,
        ctrlKey: false,
        pointerId: 1,
        clientX: 40,
        clientY: 16,
        currentTarget: tabA,
      } as unknown as ReactPointerEvent<HTMLElement>,
      "x",
      (key, to) => drops.push([key, to]),
    );

    // Move past DRAG_START (4px) so tab lifts
    window.dispatchEvent(pointerEvent("pointermove", 70, 1));
    expect(tabA.hasAttribute("data-lifted")).toBe(true);

    // Guarded Escape variants must keep the drag active
    const prevented = keyEvent("Escape");
    prevented.preventDefault();
    window.dispatchEvent(prevented);
    window.dispatchEvent(keyEvent("Escape", { isComposing: true }));
    window.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
    window.dispatchEvent(keyEvent("Escape", { metaKey: true }));
    window.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
    window.dispatchEvent(keyEvent("Escape", { altKey: true }));
    window.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    expect(tabA.hasAttribute("data-lifted")).toBe(true);
    expect(drops).toEqual([]);

    // Plain Escape cancels the drag and resets transform
    window.dispatchEvent(keyEvent("Escape"));
    expect(tabA.hasAttribute("data-lifted")).toBe(false);
    expect(drops).toEqual([]);
  });
});
