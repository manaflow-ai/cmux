// cmux-web-test-timeout: 900
// l10n-allow-file: browser test diagnostics, not shipped UI.
// User, 2026-12-07, on Settings > Appearance > Density: "this is overlaying on top of each other,
// which is bad, I can't read it." The five density segments drew over the wrapped label "Row height
// and breathing room across workspace chrome.": the shared row rule capped a control's column at 60%
// and kept it from shrinking, its line never wrapped above 600 px, and its end alignment pushed the
// part that did not fit leftward over the label.
// Real Chromium lays out every Settings page (gallery `pages.settings`) at narrow to wide window
// widths, in English, German, Japanese, Simplified Chinese and the long pseudo-locale (the gallery's
// `locale` parameter picks the strings), and holds every row to one rule: no glyph of a row's title
// or help lies under any part of its control, no part of a control runs past its row, and a label
// beside a control keeps a readable column. A control that does not fit beside its label goes under it.
// With FAST_CHECKS_OUT set it writes a still of the Appearance page at each width and locale.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { mkdir } from "node:fs/promises";
import { chromium, type Browser, type Page } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { categories } from "../src/pages/settings/categories";

await requireBrowserLane("settings-row-overlap-browser.test.ts", async () => {
  /** One overlap or overflow on a page, as a line a failure prints. */
  type RowCollision = { row: string; what: string; px: number };

  /**
   * Runs in the page: every visible Settings row's label glyph boxes against its control's visible
   * parts. A glyph box is a line box of a text node in the label (Range.getClientRects), so a wrapped
   * help line is measured where it paints, not as the label's whole box.
   */
  function measureRowCollisions(): RowCollision[] {
    const visible = (el: Element) => {
      // Base UI switches and screen-reader radios render a clipped 1 px input; it paints nothing.
      if (el.matches('input[aria-hidden="true"], .crafted-sr-radio')) return false;
      const r = el.getBoundingClientRect();
      const style = getComputedStyle(el);
      return r.width > 1 && r.height > 1 && style.visibility !== "hidden" && Number(style.opacity) > 0;
    };
    const parts = (control: Element): Element[] =>
      [...control.children].flatMap((child) =>
        getComputedStyle(child).display === "contents" ? parts(child) : [child],
      );
    const glyphs = (label: Element): DOMRect[] => {
      const boxes: DOMRect[] = [];
      const walker = document.createTreeWalker(label, NodeFilter.SHOW_TEXT);
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        if (!node.textContent?.trim()) continue;
        const parent = node.parentElement;
        if (!parent || !visible(parent)) continue;
        const range = document.createRange();
        range.selectNodeContents(node);
        for (const box of range.getClientRects()) if (box.width > 0.5 && box.height > 0.5) boxes.push(box);
      }
      return boxes;
    };
    const overlap = (a: DOMRect, b: DOMRect) =>
      Math.min(
        Math.min(a.right, b.right) - Math.max(a.left, b.left),
        Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top),
      );
    const found: RowCollision[] = [];
    for (const row of document.querySelectorAll<HTMLElement>(".settings .row")) {
      if (!visible(row)) continue;
      const main = row.querySelector(":scope > .row-main");
      const label = main?.querySelector(":scope > .row-label");
      const control = main?.querySelector(":scope > .row-control");
      if (!main || !label || !control) continue;
      const key = row.dataset.rowKey ?? row.querySelector(".row-title")?.textContent?.trim().slice(0, 40) ?? "?";
      const shown = parts(control).filter(visible);
      if (!shown.length) continue;
      const text = glyphs(label);
      const edge = main.getBoundingClientRect();
      for (const part of shown) {
        const box = part.getBoundingClientRect();
        for (const glyph of text) {
          const px = overlap(box, glyph);
          if (px > 0.5) {
            found.push({ row: key, what: "control over label text", px: Math.round(px * 10) / 10 });
            break;
          }
        }
        const past = Math.max(edge.left - box.left, box.right - edge.right);
        if (past > 0.5) found.push({ row: key, what: "control past its row", px: Math.round(past * 10) / 10 });
      }
      // A label beside its control keeps a readable column (not squeezed to a sliver of wrapped words).
      const l = label.getBoundingClientRect();
      const beside = shown.some((part) => part.getBoundingClientRect().top < l.bottom - 0.5);
      // 150 px: a label column narrower than about 12 words of help text per line at 13 px reads as a
      // sliver; the row rule keeps max(12rem, 40%) (styles.css --row-label-min).
      const readable = Math.min(150, edge.width);
      if (beside && text.length && l.width < readable - 0.5)
        found.push({ row: key, what: "label squeezed beside its control", px: Math.round(l.width * 10) / 10 });
    }
    return found;
  }

  setDefaultTimeout(180_000);
  try {
    await (await chromium.launch({ headless: true, timeout: 30_000 })).close();
  } catch {
    console.warn("settings-row-overlap: chromium cannot launch here; skipping");
    describe.skip("settings row overlap", () => test("browser", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  const out = process.env.FAST_CHECKS_OUT;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;

  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(vite, "pages.settings", { browser, params: { variant: "appearance" } });
    if (out) await mkdir(out, { recursive: true });
  }, 240_000);
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const origin = () => `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}`;

  async function measure(variant: string, locale: string, width: number): Promise<string[]> {
    const height = 2400;
    const page: Page = await browser!.newPage({
      viewport: { width, height },
      deviceScaleFactor: out ? 2 : 1,
      reducedMotion: "reduce",
    });
    try {
      await page.goto(
        `${origin()}${galleryFrame("pages.settings", { variant, locale, colorScheme: "dark", width, height })}`,
      );
      await page.waitForFunction(() => document.documentElement.dataset.galleryReady);
      await page.mouse.move(0, 0);
      const found = await page.evaluate(measureRowCollisions);
      if (out && variant === "appearance")
        await page.screenshot({ path: path.join(out, `settings-rows-${variant}-${locale}-${width}.png`) });
      return found.map((c) => `${variant} ${locale} ${width}px / ${c.row}: ${c.what} (${c.px}px)`);
    } finally {
      await page.close();
    }
  }

  const pages = [...categories.map((category) => category.id), "agents-harnesses-registry"];
  // 420: a narrow pane (the category list stacks over the page); 560 and 760: the sidebar beside a
  // narrow page, where the Density row overlapped; 1000: a usual window.
  const widths = [420, 560, 760, 1000];
  const locales = ["en", "de", "ja", "zh-Hans", "en-XA"];

  for (const locale of locales)
    test(`every Settings page (${locale}): no control over its label or past its row`, async () => {
      const found: string[] = [];
      const runs = pages.flatMap((variant) => widths.map((width) => ({ variant, width })));
      // Four pages at once: each is its own browser page, and the runs share nothing.
      for (let i = 0; i < runs.length; i += 4)
        for (const lines of await Promise.all(runs.slice(i, i + 4).map((r) => measure(r.variant, locale, r.width))))
          found.push(...lines);
      for (const line of found) console.log(`settings-row-overlap: ${line}`);
      expect(found).toEqual([]);
    }, 600_000);
});
