// A card must identify its committed fixture, including when a reviewer switches variants.
import { beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, webkit } from "playwright";
import { buildGalleryCard, parseRenderCardArgs } from "../scripts/gallery/render-card";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("gallery-card-variant-browser.test.ts", async () => {
  setDefaultTimeout(90_000);
  const entry = "pages.changelog.go-back";
  let valid: string;
  let invalid: string;
  beforeAll(async () => {
    valid = (await buildGalleryCard(parseRenderCardArgs([`${entry}/footer-open`]))).html;
    invalid = (await buildGalleryCard(parseRenderCardArgs([`${entry}/missing-variant`]))).html;
  });

  for (const [name, engine] of [["chromium", chromium], ["webkit", webkit]] as const) {
    if (!(await probeEngineOrSkip("gallery-card-variant-browser", name, engine))) continue;
    test(`${name}: variant switches reset the fixture and publish the committed state`, async () => {
      const browser = await engine.launch({ headless: true });
      try {
        const page = await browser.newPage();
        await page.setContent(valid);
        await page.waitForSelector('html[data-gallery-card-ready="1"][data-gallery-variant="footer-open"]');
        expect(await page.locator(".wn-goback-build").count()).toBe(4);

        const select = page.locator("[data-cmux-card-select]");
        await select.selectOption("footer-open-scrolling");
        await page.waitForSelector('html[data-gallery-variant="footer-open-scrolling"]');
        expect(await page.locator(".wn-goback-build").count()).toBe(6);

        await select.selectOption("footer-open");
        await page.waitForSelector('html[data-gallery-variant="footer-open"]');
        expect(await page.locator(".wn-goback-build").count()).toBe(4);
      } finally {
        await browser.close();
      }
    });

    test(`${name}: an unknown requested variant shows an error instead of another fixture`, async () => {
      const browser = await engine.launch({ headless: true });
      try {
        const page = await browser.newPage();
        await page.setContent(invalid);
        await page.waitForSelector("html[data-gallery-card-ready]");
        expect(await page.locator("html").getAttribute("data-gallery-card-ready")).toBe("error");
        expect(await page.locator("[data-cmux-card-error]").textContent()).toContain("missing-variant");
        expect(await page.locator("html").getAttribute("data-gallery-variant")).toBeNull();
      } finally {
        await browser.close();
      }
    });
  }
});
