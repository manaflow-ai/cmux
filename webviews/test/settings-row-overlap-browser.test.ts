// cmux-web-test-timeout: 600
// l10n-allow-file: browser test diagnostics, not shipped UI.
// Every Settings row (.row-main) must keep its label (.row-label) and its control's painted parts
// (.row-control) from overlapping, and must keep controls inside the card bounds, across all
// Settings pages, narrow and medium widths, and long locales (de, ja, zh).
// Regression: .row-control capped max-width at 60% with justify-content: flex-end and .row-main
// did not wrap above 640px, so wide controls like Density's segmented pill (.crafted-seg)
// overflowed left on top of wrapped .row-label text.
// With FAST_CHECKS_OUT set it writes 2x screenshots of key narrow/localized views.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { mkdir } from "node:fs/promises";
import { chromium, type Browser, type Page } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { categories } from "../src/pages/settings/categories";

await requireBrowserLane("settings-row-overlap-browser.test.ts", async () => {
  setDefaultTimeout(240_000);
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

  async function openContext(locale: string, viewport: { width: number; height: number }) {
    const context = await browser!.newContext({
      locale,
      viewport,
      deviceScaleFactor: out ? 2 : 1,
      reducedMotion: "reduce",
    });
    const page = await context.newPage();
    return { context, page };
  }

  async function gotoVariant(
    page: Page,
    variant: string,
    locale: string,
    width: number,
    height: number,
    colorScheme: "dark" | "light" = "dark",
  ) {
    await page.goto(`${origin()}${galleryFrame("pages.settings", { variant, locale, colorScheme, width, height })}`);
    await page.waitForFunction(() => document.documentElement.dataset.galleryReady);
    await page.mouse.move(0, 0);
  }

  type Violation = {
    page: string;
    locale: string;
    width: number;
    row: string;
    kind: "overlap" | "overflow" | "crushed-label";
    detail: string;
  };

  async function auditPage(page: Page, variant: string, locale: string, width: number): Promise<Violation[]> {
    return page.evaluate(
      ({ variant, locale, width }) => {
        const violations: Violation[] = [];
        const visible = (el: Element): boolean => {
          if (el.matches('input[aria-hidden="true"], .crafted-sr-radio, .reset-slot, .inherit-badge')) return false;
          const r = el.getBoundingClientRect();
          const style = getComputedStyle(el);
          return r.width > 0 && r.height > 0 && style.visibility !== "hidden" && Number(style.opacity) > 0;
        };
        const flattenParts = (el: Element): Element[] =>
          [...el.children].flatMap((child) =>
            getComputedStyle(child).display === "contents" ? flattenParts(child) : [child],
          );
        const unionRect = (els: Element[]) => {
          let left = Infinity;
          let top = Infinity;
          let right = -Infinity;
          let bottom = -Infinity;
          for (const el of els) {
            const r = el.getBoundingClientRect();
            if (r.width <= 0 || r.height <= 0) continue;
            left = Math.min(left, r.left);
            top = Math.min(top, r.top);
            right = Math.max(right, r.right);
            bottom = Math.max(bottom, r.bottom);
          }
          return left < right && top < bottom
            ? { left, top, right, bottom, width: right - left, height: bottom - top }
            : null;
        };
        const textRect = (el: Element) => {
          const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
          let left = Infinity;
          let top = Infinity;
          let right = -Infinity;
          let bottom = -Infinity;
          for (let node = walker.nextNode(); node; node = walker.nextNode()) {
            if (!node.textContent?.trim()) continue;
            const range = document.createRange();
            range.selectNodeContents(node);
            for (const r of range.getClientRects()) {
              if (r.width <= 0 || r.height <= 0) continue;
              left = Math.min(left, r.left);
              top = Math.min(top, r.top);
              right = Math.max(right, r.right);
              bottom = Math.max(bottom, r.bottom);
            }
          }
          return left < right && top < bottom
            ? { left, top, right, bottom, width: right - left, height: bottom - top }
            : null;
        };

        for (const row of document.querySelectorAll<HTMLElement>(".rows .row")) {
          if (row.classList.contains("row-note") || !visible(row)) continue;
          const main = row.querySelector<HTMLElement>(":scope > .row-main");
          if (!main || !visible(main)) continue;
          const label = main.querySelector<HTMLElement>(":scope > .row-label");
          const control = main.querySelector<HTMLElement>(
            ":scope > .row-control, :scope > .row-control-menu > .row-control",
          );
          if (!label || !control || !visible(label)) continue;

          const parts = flattenParts(control).filter(visible);
          if (parts.length === 0) continue;

          const rowName =
            row.dataset.rowKey ??
            row.dataset.harness ??
            row.querySelector(".row-title")?.textContent?.trim().slice(0, 48) ??
            "unnamed-row";

          const lRect = label.getBoundingClientRect();
          const tRect = textRect(label) ?? lRect;
          const cRect = unionRect(parts);
          const rowRect = row.getBoundingClientRect();
          if (!cRect) continue;

          // 1. Overlap between label text (or label box) and control painted parts.
          const overlapX = Math.min(tRect.right, cRect.right) - Math.max(tRect.left, cRect.left);
          const overlapY = Math.min(tRect.bottom, cRect.bottom) - Math.max(tRect.top, cRect.top);
          if (overlapX > 0.5 && overlapY > 0.5) {
            violations.push({
              page: variant,
              locale,
              width,
              row: rowName,
              kind: "overlap",
              detail: `label(${tRect.left.toFixed(1)}..${tRect.right.toFixed(1)}, ${tRect.top.toFixed(1)}..${tRect.bottom.toFixed(1)}) overlaps control(${cRect.left.toFixed(1)}..${cRect.right.toFixed(1)}, ${cRect.top.toFixed(1)}..${cRect.bottom.toFixed(1)}) by ${overlapX.toFixed(1)}x${overlapY.toFixed(1)}px`,
            });
          }

          // 2. Control painted parts must stay inside the row's horizontal bounds.
          if (cRect.left < rowRect.left - 1 || cRect.right > rowRect.right + 1) {
            violations.push({
              page: variant,
              locale,
              width,
              row: rowName,
              kind: "overflow",
              detail: `control(${cRect.left.toFixed(1)}..${cRect.right.toFixed(1)}) overflows row(${rowRect.left.toFixed(1)}..${rowRect.right.toFixed(1)})`,
            });
          }

          // 3. Label must not be crushed into an unreadable sliver beside a control.
          const mainRect = main.getBoundingClientRect();
          const minLabelWidth = Math.min(80, mainRect.width * 0.5);
          if (label.textContent?.trim() && lRect.width < minLabelWidth) {
            violations.push({
              page: variant,
              locale,
              width,
              row: rowName,
              kind: "crushed-label",
              detail: `label width ${lRect.width.toFixed(1)}px < ${minLabelWidth.toFixed(1)}px (row-main ${mainRect.width.toFixed(1)}px)`,
            });
          }
        }
        return violations;
      },
      { variant, locale, width },
    );
  }

  const allPages = [...categories.map((category) => category.id), "agents-harnesses-registry"];

  test("every Settings page has zero row label/control overlap at narrow, medium, and desktop widths (en)", async () => {
    const found: Violation[] = [];
    for (const width of [480, 720, 1000]) {
      const { context, page } = await openContext("en-US", { width, height: 2000 });
      try {
        for (const variant of allPages) {
          await gotoVariant(page, variant, "en", width, 2000, "dark");
          found.push(...(await auditPage(page, variant, "en", width)));
          if (out && variant === "appearance" && (width === 480 || width === 720 || width === 1000)) {
            const card = page.locator('[data-card="textSize"]').first();
            if (await card.count()) {
              await card.screenshot({ path: path.join(out, `appearance-density-en-${width}-dark.png`) });
            }
          }
        }
      } finally {
        await context.close();
      }
    }
    if (out) {
      const { context, page } = await openContext("en-US", { width: 720, height: 1200 });
      try {
        await gotoVariant(page, "appearance", "en", 720, 1200, "light");
        const card = page.locator('[data-card="textSize"]').first();
        if (await card.count()) {
          await card.screenshot({ path: path.join(out, `appearance-density-en-720-light.png`) });
        }
      } finally {
        await context.close();
      }
    }
    for (const v of found)
      console.log(`settings-row-overlap: [${v.locale} ${v.width}px] ${v.page} / ${v.row} (${v.kind}): ${v.detail}`);
    expect(found).toEqual([]);
  }, 480_000);

  test("every Settings page has zero row label/control overlap in long locales (de, ja, zh) at narrow and medium widths", async () => {
    const found: Violation[] = [];
    for (const locale of ["de", "ja", "zh-Hans"]) {
      for (const width of [480, 720]) {
        const { context, page } = await openContext(locale, { width, height: 2000 });
        try {
          for (const variant of allPages) {
            await gotoVariant(page, variant, locale, width, 2000, "dark");
            found.push(...(await auditPage(page, variant, locale, width)));
            if (out && variant === "appearance" && width === 720) {
              const card = page.locator('[data-card="textSize"]').first();
              if (await card.count()) {
                await card.screenshot({ path: path.join(out, `appearance-density-${locale}-${width}-dark.png`) });
              }
            }
          }
        } finally {
          await context.close();
        }
      }
    }
    for (const v of found)
      console.log(`settings-row-overlap: [${v.locale} ${v.width}px] ${v.page} / ${v.row} (${v.kind}): ${v.detail}`);
    expect(found).toEqual([]);
  }, 480_000);
});
