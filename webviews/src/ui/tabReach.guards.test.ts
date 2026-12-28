import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { keepTabOnScreen, leaveLayerOnScreen } from "./tabReach";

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
    getComputedStyle: win.getComputedStyle.bind(win),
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

describe("tabReach IME composition guards", () => {
  test("leaveLayerOnScreen and keepTabOnScreen ignore IME Tab (isComposing / keyCode 229)", () => {
    const rect = (top: number, bottom: number) =>
      ({
        top,
        bottom,
        left: 0,
        right: 100,
        width: 100,
        height: bottom - top,
        x: 0,
        y: top,
        toJSON: () => ({}),
      }) as DOMRect;

    const beforeBtn = document.createElement("button");
    beforeBtn.getBoundingClientRect = () => rect(10, 40);

    const region = document.createElement("div");
    region.getBoundingClientRect = () => rect(100, 300);
    const offscreenBtn = document.createElement("button");
    offscreenBtn.getBoundingClientRect = () => rect(500, 530);
    const onscreenBtn = document.createElement("button");
    onscreenBtn.getBoundingClientRect = () => rect(120, 150);
    region.append(offscreenBtn, onscreenBtn);

    const layer = document.createElement("div");
    const layerBtn = document.createElement("button");
    layerBtn.getBoundingClientRect = () => rect(200, 230);
    layer.append(layerBtn);

    document.body.append(beforeBtn, region, layer);
    document.elementFromPoint = (_x: number, y: number) => (y >= 100 && y <= 300 ? onscreenBtn : beforeBtn);

    // keepTabOnScreen: focus beforeBtn; IME Tab must not preventDefault or jump to onscreenBtn
    const cleanup = keepTabOnScreen(region);
    try {
      beforeBtn.focus();
      const ime1 = keyEvent("Tab", { isComposing: true });
      document.dispatchEvent(ime1);
      expect(ime1.defaultPrevented).toBe(false);
      expect(document.activeElement).toBe(beforeBtn);

      const ime2 = keyEvent("Tab", { keyCode: 229 });
      document.dispatchEvent(ime2);
      expect(ime2.defaultPrevented).toBe(false);
      expect(document.activeElement).toBe(beforeBtn);

      // Plain Tab skips offscreenBtn and focuses onscreenBtn
      const plain = keyEvent("Tab");
      document.dispatchEvent(plain);
      expect(plain.defaultPrevented).toBe(true);
      expect(document.activeElement).toBe(onscreenBtn);
    } finally {
      cleanup();
    }

    // leaveLayerOnScreen: IME Tab must not redirect focus
    layerBtn.focus();
    const layerIme = keyEvent("Tab", { shiftKey: true, keyCode: 229 });
    Object.defineProperty(layerIme, "target", { value: layerBtn });
    leaveLayerOnScreen(layer, layerIme);
    expect(layerIme.defaultPrevented).toBe(false);
    expect(document.activeElement).toBe(layerBtn);
  });
});
