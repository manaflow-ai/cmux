// Settings > Loading Indicator > Indicator style did nothing on the pages (the user: "none of these settings
// actually work for changing the loading indicator"): every Spinner drew the arc whatever the setting, and the
// pages were never told the setting. The app now writes it on `<html>` as `data-status-indicator-style` with the
// theme (WebTheme, applyAgentTheme), and Spinner, the one running mark of every page, reads it there and draws
// that style, redrawing when it changes. The default arc stays exactly as it was.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { renderToStaticMarkup } from "react-dom/server";
import { teardownDom } from "../../../../test/support/domTeardown";
import { SHARED_LOOP_KEYFRAMES } from "../../../ui/spinnerClock";
import {
  readStatusIndicatorStyle,
  STATUS_INDICATOR_STYLE_ATTRIBUTE,
  STATUS_INDICATOR_STYLES,
  type StatusIndicatorStyle,
} from "../../../ui/statusIndicatorStyle";
import { BRAILLE_FRAMES, Spinner } from "./Spinner";

const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "MutationObserver",
  "IS_REACT_ACT_ENVIRONMENT",
];
const scope = globalThis as Record<string, unknown>;
const saved: [string, boolean, unknown][] = [];
let dom: JSDOM;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  for (const key of KEYS) saved.push([key, key in scope, scope[key]]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    MutationObserver: dom.window.MutationObserver,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
});
afterAll(() => teardownDom(saved, { window: dom.window }));

const root = () => document.documentElement;
afterEach(() => root().removeAttribute(STATUS_INDICATOR_STYLE_ATTRIBUTE));

function draw(style: StatusIndicatorStyle | null, props: Parameters<typeof Spinner>[0] = {}): string {
  if (style) root().setAttribute(STATUS_INDICATOR_STYLE_ATTRIBUTE, style);
  else root().removeAttribute(STATUS_INDICATOR_STYLE_ATTRIBUTE);
  return renderToStaticMarkup(<Spinner {...props} />);
}

describe("the loading indicator style setting on the pages", () => {
  test("the default (no attribute) and arc draw the unchanged arc", () => {
    const unset = draw(null);
    expect(unset).toContain("cv-spinner__arc");
    expect(unset).not.toContain("data-spinner-style");
    expect(draw("arc")).toBe(unset);
    expect(draw("arc", { loading: true, look: "track" })).toBe(draw(null, { loading: true, look: "track" }));
  });

  test("an unknown value falls back to the default arc", () => {
    root().setAttribute(STATUS_INDICATOR_STYLE_ATTRIBUTE, "sparkles");
    expect(readStatusIndicatorStyle(root())).toBe("arc");
    expect(renderToStaticMarkup(<Spinner />)).toBe(draw(null));
  });

  for (const loading of [false, true]) {
    const what = loading ? "loading" : "agent work";
    test(`native draws eight stepping spokes (${what})`, () => {
      const html = draw("native", { loading });
      expect(html).toContain('data-spinner-style="native"');
      expect(html.match(/cv-spinner__native-spoke/g)?.length).toBe(8);
      expect(html).not.toContain("cv-spinner__arc");
    });
    test(`dot draws one pulsing dot (${what})`, () => {
      const html = draw("dot", { loading });
      expect(html).toContain('data-spinner-style="dot"');
      expect(html.match(/cv-spinner__pulse/g)?.length).toBe(1);
      expect(html).not.toContain("cv-spinner__arc");
    });
    test(`braille draws the terminal's frames (${what})`, () => {
      const html = draw("braille", { loading });
      expect(html).toContain('data-spinner-style="braille"');
      for (const frame of BRAILLE_FRAMES) expect(html).toContain(frame);
      expect(html).not.toContain("cv-spinner__arc");
    });
    test(`none draws nothing but keeps the slot (${what})`, () => {
      const html = draw("none", { loading, size: 14 });
      expect(html).toContain('data-spinner-style="none"');
      expect(html).toContain('width="14"');
      expect(html).not.toMatch(/<(path|circle|text)\b/);
    });
  }

  test("a loading spinner still never marks itself as agent work", () => {
    for (const style of STATUS_INDICATOR_STYLES) expect(draw(style, { loading: true })).not.toContain("data-working");
  });

  test("the style covers the track look too, never the gallery's dots", () => {
    expect(draw("braille", { look: "track" })).toContain('data-spinner-style="braille"');
    const dots = draw("braille", { look: "dots" });
    expect(dots).toContain("cv-spinner--dots");
    expect(dots).not.toContain("data-spinner-style");
  });

  test("each moving style runs on the shared clock's period", async () => {
    const css = await Bun.file(`${import.meta.dir}/spinner.css`).text();
    expect(css).toMatch(
      /\[data-spinner-style="native"\] \{\s*animation: cmux-spin var\(--cmux-spinner-period, 2000ms\) steps\(8, end\)/,
    );
    expect(css).toMatch(/\[data-spinner-style="dot"\] \.cv-spinner__pulse \{\s*animation: cmux-breathe /);
    expect(css).toMatch(
      /\[data-spinner-style="braille"\] \.cv-spinner__braille \{\s*animation: cmux-braille-frames var\(--cmux-spinner-period, 2000ms\) steps\(10, end\)/,
    );
    expect(SHARED_LOOP_KEYFRAMES.has("cmux-braille-frames")).toBe(true);
    expect(SHARED_LOOP_KEYFRAMES.has("cmux-breathe")).toBe(true);
  });

  test("a change of the setting redraws mounted spinners", async () => {
    const host = document.createElement("div");
    document.body.append(host);
    const reactRoot = createRoot(host);
    try {
      await act(async () => reactRoot.render(<Spinner />));
      expect(host.querySelector(".cv-spinner__arc")).not.toBeNull();
      for (const style of [...STATUS_INDICATOR_STYLES, "arc" as const]) {
        await act(async () => {
          root().setAttribute(STATUS_INDICATOR_STYLE_ATTRIBUTE, style);
          await new Promise((resolve) => setTimeout(resolve, 0));
        });
        const svg = host.querySelector("svg.cv-spinner");
        expect(svg?.getAttribute("data-spinner-style") ?? "arc").toBe(style);
      }
    } finally {
      await act(async () => reactRoot.unmount());
      host.remove();
    }
  });
});
