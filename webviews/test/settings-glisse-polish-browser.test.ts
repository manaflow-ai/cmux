// cmux-web-test-timeout: 600
// l10n-allow-file: browser regression tests for Settings Glisse controls polish.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("settings-glisse-polish-browser.test.ts", async () => {
  setDefaultTimeout(240_000);
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>>;
  let browser: Browser;
  let port = 0;

  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    port = (vite.httpServer!.address() as { port: number }).port;
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(vite, "pages.settings", { browser, params: { variant: "general" } });
  }, 240_000);

  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  async function open(entry: string, variant: string, colorScheme: "light" | "dark" = "dark") {
    const page = await browser.newPage({
      viewport: { width: 1000, height: 760 },
      deviceScaleFactor: 2,
      reducedMotion: "no-preference",
    });
    await page.goto(
      `http://127.0.0.1:${port}${galleryFrame(entry, { variant, width: 1000, height: 760, colorScheme })}`,
    );
    await page.waitForFunction(() => Boolean(document.documentElement.dataset.galleryReady));
    return page;
  }

  test("switch dimensions are 44x20 with a 26x16 pill thumb inset 2px at rest", async () => {
    const page = await open("pages.settings", "general", "dark");
    try {
      const toggle = page.locator('[data-row-key="app.warnBeforeQuitShortcut"] [role="switch"]').first();
      await toggle.waitFor();
      await toggle.scrollIntoViewIfNeeded();
      const box = await toggle.boundingBox();
      expect(box).not.toBeNull();
      expect(Math.abs(box!.width - 44)).toBeLessThanOrEqual(0.5);
      expect(Math.abs(box!.height - 20)).toBeLessThanOrEqual(0.5);

      const thumbBox = await toggle.locator(".lg-switch-thumb").boundingBox();
      expect(thumbBox).not.toBeNull();
      expect(Math.abs(thumbBox!.width - 26)).toBeLessThanOrEqual(1);
      expect(Math.abs(thumbBox!.height - 16)).toBeLessThanOrEqual(1);
      // Centered vertically inside the 20px track (~2px top/bottom inset).
      const topInset = thumbBox!.y - box!.y;
      const bottomInset = box!.y + box!.height - (thumbBox!.y + thumbBox!.height);
      expect(Math.abs(topInset - 2)).toBeLessThanOrEqual(1);
      expect(Math.abs(bottomInset - 2)).toBeLessThanOrEqual(1);
    } finally {
      await page.close();
    }
  });

  test("dragging a switch knob far left or right clamps strictly to the track", async () => {
    const page = await open("pages.settings", "general", "dark");
    try {
      const selector = '[data-row-key="app.warnBeforeQuitShortcut"] [role="switch"]';
      const toggle = page.locator(selector).first();
      await toggle.waitFor();
      await toggle.scrollIntoViewIfNeeded();
      const box = (await toggle.boundingBox())!;
      const cx = box.x + box.width / 2;
      const cy = box.y + box.height / 2;

      // Press and drag 250px to the left, then 250px to the right while holding.
      await page.mouse.move(cx, cy);
      await page.mouse.down();
      await page.mouse.move(cx - 250, cy, { steps: 6 });
      await page.waitForFunction(
        (sel) => {
          const el = document.querySelector<HTMLElement>(sel);
          const thumb = el?.querySelector<HTMLElement>(".lg-switch-thumb");
          return Boolean(el && el.hasAttribute("data-lifted") && thumb && (parseFloat(thumb.style.translate) || 0) < 7);
        },
        selector,
      );
      const leftDrag = await page.evaluate((sel) => {
        const el = document.querySelector<HTMLElement>(sel)!;
        const thumb = el.querySelector<HTMLElement>(".lg-switch-thumb")!;
        const x = parseFloat(thumb.style.translate) || 0;
        return { x, trackRect: el.getBoundingClientRect().toJSON(), thumbRect: thumb.getBoundingClientRect().toJSON() };
      }, selector);
      expect(leftDrag.x).toBeGreaterThanOrEqual(-0.25);
      expect(leftDrag.x).toBeLessThanOrEqual(14.25);

      await page.mouse.move(cx + 250, cy, { steps: 6 });
      await page.waitForFunction(
        (sel) => {
          const thumb = document.querySelector<HTMLElement>(`${sel} .lg-switch-thumb`);
          return Boolean(thumb && parseFloat(thumb.style.translate) > 7);
        },
        selector,
      );
      const rightDrag = await page.evaluate((sel) => {
        const el = document.querySelector<HTMLElement>(sel)!;
        const thumb = el.querySelector<HTMLElement>(".lg-switch-thumb")!;
        const x = parseFloat(thumb.style.translate) || 0;
        return { x, trackRect: el.getBoundingClientRect().toJSON(), thumbRect: thumb.getBoundingClientRect().toJSON() };
      }, selector);
      await page.mouse.up();

      expect(rightDrag.x).toBeGreaterThanOrEqual(-0.25);
      expect(rightDrag.x).toBeLessThanOrEqual(14.25);
    } finally {
      await page.close();
    }
  });

  test("all Settings controls including comboboxes, buttons, inputs and search are fully rounded", async () => {
    const page = await open("pages.settings", "appearance", "dark");
    try {
      await page.locator(".theme-button").first().waitFor();
      const radii = await page.evaluate(() => {
        const check = (selector: string) =>
          [...document.querySelectorAll<HTMLElement>(selector)]
            .filter((el) => el.getBoundingClientRect().height > 0)
            .slice(0, 4)
            .map((el) => {
              const r = el.getBoundingClientRect();
              const radius = parseFloat(getComputedStyle(el).borderTopLeftRadius) || 0;
              return { selector, height: r.height, radius, pill: radius >= r.height / 2 - 0.5 };
            });
        return [
          ...check(".glisse-select .ui-select-button"),
          ...check(".theme-button"),
          ...check(".search-input"),
          ...check(".row-control .button:not(.thumb-opt)"),
          ...check(".glisse-segmented"),
          ...check(".crafted-seg"),
          ...check(".crafted-seg-item"),
        ];
      });
      expect(radii.length).toBeGreaterThan(3);
      for (const item of radii) {
        expect(item.pill, JSON.stringify(item)).toBe(true);
      }
    } finally {
      await page.close();
    }
  });

  test("hover on pop-up button and combobox preserves specular rim and shifts subtly", async () => {
    for (const scheme of ["light", "dark"] as const) {
      const page = await open("pages.settings", "appearance", scheme);
      try {
        for (const selector of [".glisse-select .ui-select-button", ".theme-button"]) {
          const btn = page.locator(selector).first();
          await btn.waitFor();
          await btn.scrollIntoViewIfNeeded();
          const rest = await btn.evaluate((el) => {
            const s = getComputedStyle(el);
            return { bg: s.backgroundColor, shadow: s.boxShadow };
          });
          await btn.hover();
          await page.waitForFunction(
            ([sel, prevBg]) => {
              const el = document.querySelector<HTMLElement>(sel);
              return Boolean(el && getComputedStyle(el).backgroundColor !== prevBg);
            },
            [selector, rest.bg] as const,
          );
          const hovered = await btn.evaluate((el) => {
            const s = getComputedStyle(el);
            return { bg: s.backgroundColor, shadow: s.boxShadow };
          });
          // Hover must NOT wipe out the multi-layer rim shadow.
          expect(hovered.shadow, `${scheme} ${selector} rest=${rest.shadow} hover=${hovered.shadow}`).toContain("inset");
          expect((hovered.shadow.match(/\binset\b/g) ?? []).length, `${scheme} ${selector}`).toBeGreaterThanOrEqual(3);
          expect(hovered.bg, `${scheme} ${selector} should subtly shift on hover`).not.toBe(rest.bg);
        }
      } finally {
        await page.close();
      }
    }
  });

  test("pop-up menu stacks cleanly above rows with no underlying backdrop-filter punch-through", async () => {
    const page = await open("pages.settings", "general", "dark");
    try {
      const trigger = page.locator('[data-row-key="app.quitBehavior"] .ui-select-button').first();
      await trigger.waitFor();
      await trigger.scrollIntoViewIfNeeded();

      // Resting controls on the page must not create nested backdrop-filter layers that punch through menus.
      const restingFilters = await page.evaluate(() => {
        const read = (sel: string) => {
          const el = document.querySelector<HTMLElement>(sel);
          if (!el) return null;
          const s = getComputedStyle(el);
          return s.backdropFilter || (s as CSSStyleDeclaration & { webkitBackdropFilter?: string }).webkitBackdropFilter || "none";
        };
        return {
          switchThumb: read(".lg-switch:not([data-lifted]) .lg-switch-thumb"),
          selectButton: read(".glisse-select .ui-select-button"),
          segmentedGlass: read(".glisse-segmented .lg-tab-bar-glass"),
        };
      });
      expect(restingFilters.switchThumb).toBe("none");
      expect(restingFilters.selectButton).toBe("none");
      if (restingFilters.segmentedGlass !== null) {
        expect(restingFilters.segmentedGlass).toBe("none");
      }

      // Open pop-up menu and verify z-order & hit-testing at every menu item center.
      await trigger.click();
      const popup = page.locator(".ui-select-popup.glisse-menu");
      await popup.waitFor();
      const stacking = await page.evaluate(() => {
        const menu = document.querySelector<HTMLElement>(".ui-select-popup.glisse-menu")!;
        const positioner = menu.closest<HTMLElement>(".ui-positioner")!;
        const zIndex = Number(getComputedStyle(positioner).zIndex);
        const insideRows = Boolean(menu.closest(".rows"));
        const bg = getComputedStyle(menu).backgroundColor;
        const alphaMatch = bg.match(/rgba?\([^,]+,[^,]+,[^,]+(?:,\s*([\d.]+)|\s*\/\s*([\d.]+))?\)/);
        const alpha = alphaMatch ? Number(alphaMatch[1] ?? alphaMatch[2] ?? 1) : 1;
        const items = [...menu.querySelectorAll<HTMLElement>(".ui-menu-item")];
        const hits = items.map((item) => {
          const r = item.getBoundingClientRect();
          const top = document.elementsFromPoint(r.left + r.width / 2, r.top + r.height / 2)[0];
          return { text: item.textContent?.trim(), onTop: Boolean(top && menu.contains(top)) };
        });
        return { zIndex, insideRows, bg, alpha, hits };
      });
      expect(stacking.insideRows).toBe(false);
      expect(stacking.zIndex).toBeGreaterThanOrEqual(50);
      expect(stacking.alpha).toBeGreaterThanOrEqual(0.78);
      expect(stacking.alpha).toBeLessThan(0.95);
      expect(stacking.hits.length).toBeGreaterThan(0);
      for (const hit of stacking.hits) {
        expect(hit.onTop, JSON.stringify(hit)).toBe(true);
      }
    } finally {
      await page.close();
    }
  });

  test("disabled controls do not double-dim inside inactive rows and render cleanly when standalone disabled", async () => {
    const page = await open("pages.settings-controls", "managed", "dark");
    try {
      const managedSwitch = page.locator('[data-row-key="browser.remoteLocalhost"] [role="switch"]').first();
      await managedSwitch.waitFor();
      const managedState = await managedSwitch.evaluate((el) => {
        const s = getComputedStyle(el);
        const thumb = el.querySelector<HTMLElement>(".lg-switch-thumb")!;
        return {
          disabled: (el as HTMLButtonElement).disabled,
          opacity: parseFloat(s.opacity),
          thumbFilter: getComputedStyle(thumb).backdropFilter,
        };
      });
      expect(managedState.disabled).toBe(true);
      expect(managedState.opacity).toBeGreaterThanOrEqual(0.4);
      expect(managedState.opacity).toBeLessThanOrEqual(0.55);
      expect(managedState.thumbFilter).toBe("none");
    } finally {
      await page.close();
    }

    // Verify an inactive dependent row does not double-dim its disabled Glisse switch.
    const page2 = await open("pages.settings", "general", "dark");
    try {
      const inactiveSwitch = await page2.evaluate(() => {
        const row = document.querySelector<HTMLElement>(".row:has(.lg-switch)");
        if (!row) return null;
        row.setAttribute("data-inactive", "");
        const sw = row.querySelector<HTMLButtonElement>(".lg-switch")!;
        sw.disabled = true;
        const rowMainOpacity = parseFloat(getComputedStyle(row.querySelector(".row-main")!).opacity);
        const switchOpacity = parseFloat(getComputedStyle(sw).opacity);
        return { rowMainOpacity, switchOpacity, effective: rowMainOpacity * switchOpacity };
      });
      expect(inactiveSwitch).not.toBeNull();
      expect(inactiveSwitch!.switchOpacity).toBe(1);
      expect(inactiveSwitch!.effective).toBeGreaterThanOrEqual(0.4);
    } finally {
      await page2.close();
    }
  });
});
