// A self-contained card must use its requested locale, not the viewer's browser language.
import { beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import fs from "node:fs";
import { chromium, webkit } from "playwright";
import { assembleCardHtml, buildGalleryCard, parseRenderCardArgs } from "../scripts/gallery/render-card";
import { pseudoText } from "../src/gallery/pseudo";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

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

await requireBrowserLane("gallery-card-locale-browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  const locales = ["ja", "ar", "ar-XB"] as const;
  const cards = new Map<string, string>();
  let catalog: Record<string, Record<string, string>>;
  beforeAll(async () => {
    for (const locale of locales) {
      const card = await buildGalleryCard(parseRenderCardArgs(["pages.changelog.go-back/footer-open", "--locale", locale]));
      cards.set(locale, card.html);
    }
    catalog = JSON.parse(fs.readFileSync(new URL("../src/pages/changelog/generated/strings.json", import.meta.url), "utf8"));
  });

  for (const [name, engine] of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as const) {
    if (!(await probeEngineOrSkip("gallery-card-locale-browser", name, engine))) continue;
    test(`${name}: localized cards honor language, RTL and actual translated controls`, async () => {
      const browser = await engine.launch({ headless: true });
      try {
        const context = await browser.newContext({ locale: "en-US" });
        for (const locale of locales) {
          const page = await context.newPage();
          await page.setContent(cards.get(locale)!);
          const key = "updates.goBack.section";
          const expected = locale === "ar-XB" ? pseudoText(catalog.en![key]!, locale) : catalog[locale]![key]!;
          expect(expected).not.toBe(catalog.en![key]);
          const region = page.locator(".wn-goback");
          await region.waitFor();
          expect(await region.getAttribute("aria-label")).toBe(expected);
          expect(await page.locator("html").getAttribute("lang")).toBe(locale);
          expect(await page.locator("html").getAttribute("dir")).toBe(locale.startsWith("ar") ? "rtl" : "ltr");
          expect(await page.evaluate(() => navigator.language)).toBe(locale);
          expect(await page.evaluate(() => [...navigator.languages])).toEqual([locale]);
          await page.close();
        }
      } finally {
        await browser.close();
      }
    });
  }
});
