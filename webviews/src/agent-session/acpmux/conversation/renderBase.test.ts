import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { renderFrameCSS } from "./renderBase";

const scope = globalThis as Record<string, unknown>;
const keys = ["window", "document", "getComputedStyle"] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  });
});

afterAll(() => {
  dom.window.close();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

describe("renderFrameCSS font smoothing", () => {
  afterEach(() => {
    document.documentElement.removeAttribute("data-cmux-font-smoothing");
  });

  test("emits subpixel-antialiased override when host sets subpixel", () => {
    document.documentElement.setAttribute("data-cmux-font-smoothing", "subpixel");
    const css = renderFrameCSS();
    expect(css).toContain("-webkit-font-smoothing:subpixel-antialiased !important");
  });

  test("emits antialiased override when host sets antialiased", () => {
    document.documentElement.setAttribute("data-cmux-font-smoothing", "antialiased");
    const css = renderFrameCSS();
    expect(css).toContain("-webkit-font-smoothing:antialiased !important");
  });

  test("omits forced smoothing override when host attribute is unset", () => {
    document.documentElement.removeAttribute("data-cmux-font-smoothing");
    const css = renderFrameCSS();
    expect(css).not.toContain("-webkit-font-smoothing:subpixel-antialiased !important");
    expect(css).not.toContain("-webkit-font-smoothing:antialiased !important");
  });
});
