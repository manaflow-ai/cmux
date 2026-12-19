import { expect, test } from "bun:test";
import { assembleCardHtml, parseRenderCardArgs } from "../scripts/gallery/render-card";

test("gallery card rejects unknown locales instead of silently showing English", () => {
  expect(() => parseRenderCardArgs(["pages.changelog.go-back", "--locale", "zz-unknown"])).toThrow(/--locale/);
});

test("the locale bootstrap precedes the bundle in plain and compressed cards", () => {
  for (const compress of ["never", "always"] as const) {
    const { html } = assembleCardHtml({ title: "Fixture", css: "", js: "void 0;", locale: "ar", compress });
    expect(html).toContain('lang="ar" dir="rtl"');
    const bootstrap = html.indexOf("globalThis.__cmuxAppLanguage");
    expect(bootstrap).toBeGreaterThan(0);
    expect(bootstrap).toBeLessThan(html.indexOf('<div id="cmux-card-app">'));
  }
});
