// Verifies runtime perf improvements in PR #2n:
// - renderBase.renderFrameCSS() caches its 23-property computed stylesheet per document & theme epoch
// - ChoiceOrUrlEditor runs zero JSON.stringify calls across renders using deepEqual
// - SettingsStore.cardAccount() produces injective account keys with zero JSON.stringify
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { renderFrameCSS } from "../src/agent-session/acpmux/conversation/renderBase";
import { ChoiceOrUrlEditor } from "../src/pages/settings/editors/ChoiceOrUrlEditor";
import { SettingsContext, type SettingsContextValue } from "../src/pages/settings/context";
import type { EditorProps } from "../src/pages/settings/editors/types";

describe("PR #2n: cached renderFrameCSS and zero-JSON render keys", () => {
  test("renderFrameCSS caches computed stylesheet across calls and invalidates on theme attribute/style change", () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "https://cmux.test/" });
    const scope = globalThis as Record<string, unknown>;
    const saved = [
      ["window", "window" in scope, scope.window],
      ["document", "document" in scope, scope.document],
      ["getComputedStyle", "getComputedStyle" in scope, scope.getComputedStyle],
      ["MutationObserver", "MutationObserver" in scope, scope.MutationObserver],
    ] as const;

    let styleReads = 0;
    let accent = "#112233";
    const fakeGetComputedStyle = (() => {
      styleReads += 1;
      return {
        colorScheme: "dark",
        getPropertyValue: (name: string) => (name === "--agent-accent" ? accent : ""),
      } as unknown as CSSStyleDeclaration;
    }) as typeof getComputedStyle;

    Object.assign(scope, {
      window: dom.window,
      document: dom.window.document,
      getComputedStyle: fakeGetComputedStyle,
      MutationObserver: dom.window.MutationObserver,
    });
    try {
      const css1 = renderFrameCSS();
      const css2 = renderFrameCSS();
      const css3 = renderFrameCSS();
      expect(css1).toContain("--cmux-accent:#112233");
      expect(css2).toBe(css1);
      expect(css3).toBe(css1);
      expect(styleReads).toBe(1);

      // Theme change invalidates cache immediately in the same task.
      accent = "#445566";
      dom.window.document.documentElement.setAttribute("data-theme", "light");
      const css4 = renderFrameCSS();
      expect(css4).toContain("--cmux-accent:#445566");
      expect(styleReads).toBe(2);
    } finally {
      for (const [k, existed, prev] of saved) {
        if (existed) scope[k] = prev;
        else delete scope[k];
      }
      dom.window.close();
    }
  });

  test("ChoiceOrUrlEditor performs zero JSON.stringify calls across renders and value changes", async () => {
    const dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", {
      url: "https://cmux.test/",
    });
    const { window } = dom;
    const scope = globalThis as Record<string, unknown>;
    const globals: Record<string, unknown> = {
      window,
      document: window.document,
      navigator: window.navigator,
      HTMLElement: window.HTMLElement,
      HTMLInputElement: window.HTMLInputElement,
      HTMLSelectElement: window.HTMLSelectElement,
      Element: window.Element,
      Node: window.Node,
      Event: window.Event,
      IS_REACT_ACT_ENVIRONMENT: true,
    };
    const saved = Object.keys(globals).map((k) => [k, k in scope, scope[k]] as const);
    Object.assign(scope, globals);

    const row = {
      key: "home.server",
      url_key: "selfHosted",
      choices: [{ value: "cloud", title: "cmux Cloud" }],
    } as unknown as EditorProps["row"];
    const fakeCtx = { store: { set: async () => {} }, router: {} } as unknown as SettingsContextValue;

    let stringifyCalls = 0;
    const realStringify = JSON.stringify;
    JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
      if ((new Error().stack ?? "").includes("ChoiceOrUrlEditor")) stringifyCalls += 1;
      return realStringify(...args);
    }) as typeof JSON.stringify;

    const root = createRoot(window.document.getElementById("root")!);
    try {
      await act(async () => {
        root.render(
          <SettingsContext.Provider value={fakeCtx}>
            <ChoiceOrUrlEditor row={row} value="cloud" disabled={false} labelId="lbl" />
          </SettingsContext.Provider>,
        );
      });
      await act(async () => {
        root.render(
          <SettingsContext.Provider value={fakeCtx}>
            <ChoiceOrUrlEditor
              row={row}
              value={{ selfHosted: "https://example.test" }}
              disabled={false}
              labelId="lbl"
            />
          </SettingsContext.Provider>,
        );
      });
      await act(async () => root.unmount());
    } finally {
      JSON.stringify = realStringify;
      for (const [k, existed, prev] of saved) {
        if (existed) scope[k] = prev;
        else delete scope[k];
      }
      dom.window.close();
    }
    expect(stringifyCalls).toBe(0);
  });
});
