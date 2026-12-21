// cmux-web-test-timeout: 300
// The quiet row's model button (Leo 2026-10-21, of #23742's capture: "What is this ugly nonsense. We
// ALREADY FIXED THE FONTS. THE BOLT DOESN'T GO THERE"), measured on the real composer in Chromium
// (the bolt's move into the model button is its own change, with its own tests):
//   - the button is quiet text: no edge, ring or fill at rest; the effort, its own chip after the
//     model since Aziz, 2026-12-15 (match the iPhone composer's model and effort pickers), one step
//     back of the name;
//     keyboard focus (a real Tab: a click, code focus or Esc draws none, FOCUS-RING,
//     src/ui/focusModality.ts) draws the soft pill, never the bright ring
//     the capture showed. The gallery stage loads no pages/shared/desktop.css, so that sheet is put in
//     the page as the app's pane has it, and what the shared ring then draws is measured: a 1 px
//     hairline at 22%, not its own 1.5 px at 48%;
//   - the context ring sits on the row's grid: on the buttons' center line, left of the model button,
//     its glyph just before the button;
//   - the button, its labels and the mode use the composer's own font, the prompt's (the app's UI
//     font), so a fallback can never come from the row itself;
//   - the row keeps "Opus 5.5" and "Medium" while they fit (a 410 px composer: live-qa read "Opus Med" with
//     about 250 px free) and shortens only when the row runs out, with nothing cut or overlapping.
//
// CI fails the file when it cannot launch (requireBrowserLane). Locally:
// CMUX_BROWSER_TESTS=1 bun test test/composer-model-quiet.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { gateFocusVisible } from "../scripts/postcss/focusRingGate.mjs";
import { focusByKey } from "./support/focusByKey";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { gridLength } from "../src/agent-session/acpmux/transcriptGrid";
import { COMPOSER_MD, MODEL_PICKER } from "../src/agent-session/acpmux/composerSelectors";

await requireBrowserLane("composer-model-quiet.test.ts", async () => {
  setDefaultTimeout(240_000);
  /** The composer is the frame less the transcript column's edge on each side. --cv-edge
   *  (conversation.css) is var(--grid-icon-box), 16, since #27580; it was 18. design/grid.md 5.5
   *  Columns: "the minimum edge is 16", and a pane under the column's width "takes 16 on both
   *  sides and column = pane width - 32". */
  const SIDES = 2 * gridLength("icon-box");
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    describe.skip("composer model quiet", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  const ENTRY = "agent-pane.composer";
  const stageURL = (variant: string, width: number) =>
    `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}${galleryFrame(ENTRY, {
      variant,
      frame: "component",
      width,
      theme: "Apple System Colors",
      colorScheme: "dark",
    })}`;

  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(vite, [ENTRY], { browser });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const eased = (page: Page) =>
    page.waitForFunction(() =>
      document
        .getAnimations()
        .every(
          (animation) => animation.playState !== "running" || animation.effect?.getTiming().iterations === Infinity,
        ),
    );
  /** The stage `variant` at `width` px (the composer is SIDES, 32 px, narrower), settled, nothing focused. */
  const open = async (variant: string, width = 760): Promise<Page> => {
    const page = await browser!.newPage({ viewport: { width, height: 600 } });
    for (;;) {
      await page.goto(stageURL(variant, width));
      try {
        await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1", undefined, {
          timeout: 120_000,
        });
        break;
      } catch (error) {
        if (!/context was destroyed|navigat/i.test(String(error))) throw error;
      }
    }
    await page.evaluate(() => document.fonts.ready);
    await page.keyboard.press("Escape");
    await page.evaluate(() => (document.activeElement as HTMLElement | null)?.blur());
    await page.mouse.move(1, 1);
    await eased(page);
    return page;
  };
  const BUTTON = ".acpmux-composer-foot .acpmux-model .acpmux-picker-button";
  /** The level's own chip after the model (Aziz, 2026-12-15: match the iPhone composer's model and effort pickers). */
  const EFFORT = ".acpmux-composer-foot .acpmux-effort .acpmux-picker-button";
  const SHEETS = path.resolve(import.meta.dir, "../src/agent-session/acpmux");

  const look = (page: Page) =>
    page
      .locator(BUTTON)
      .first()
      .evaluate((element) => {
        const clear = (color: string) => color === "transparent" || /rgba\(.*,\s*0\)$|\/\s*0\)$/.test(color);
        const alpha = (color: string) => {
          const slash = color.match(/\/\s*([\d.]+)\)$/);
          if (slash) return Number(slash[1]);
          const rgba = color.match(/rgba\([^,]+,[^,]+,[^,]+,\s*([\d.]+)\)/);
          return rgba ? Number(rgba[1]) : 1;
        };
        const style = getComputedStyle(element);
        return {
          filled: !clear(style.backgroundColor) || style.backgroundImage !== "none",
          border:
            style.borderTopStyle !== "none" && parseFloat(style.borderTopWidth) > 0 && !clear(style.borderTopColor),
          ring: (style.boxShadow.match(/(rgba?|color)\([^)]*\)/g) ?? []).some((color) => !clear(color)),
          outline: style.outlineStyle === "none" ? 0 : parseFloat(style.outlineWidth),
          outlineAlpha: style.outlineStyle === "none" ? 0 : alpha(style.outlineColor),
        };
      });
  /** A color's luminance-weighted ink, alpha included (over the dark stage, less is dimmer). */
  const ink = (page: Page, selector: string) =>
    page
      .locator(selector)
      .first()
      .evaluate((element) => {
        const canvas = document.createElement("canvas").getContext("2d")!;
        canvas.fillStyle = "#000";
        canvas.fillRect(0, 0, 1, 1);
        canvas.fillStyle = getComputedStyle(element).color;
        canvas.fillRect(0, 0, 1, 1);
        const [r, g, b] = canvas.getImageData(0, 0, 1, 1).data;
        return 0.2126 * r! + 0.7152 * g! + 0.0722 * b!;
      });

  test("the model button is quiet text: no edge at rest, the effort a step back, a hairline on keyboard focus", async () => {
    const page = await open("quiet-chips");
    const rest = await look(page);
    expect(rest, "no fill, border, ring or outline at rest").toEqual({
      filled: false,
      border: false,
      ring: false,
      outline: 0,
      outlineAlpha: 0,
    });
    const name = await ink(page, `${BUTTON} .acpmux-model-name`);
    const effort = await ink(page, `${EFFORT} > span:not(.acpmux-fit-label)`);
    expect(effort, "the effort sits one step back of the model's name").toBeLessThan(name - 8);

    // Keyboard focus, earned by a real Tab: the soft pill, never the bright ring the shot showed. The gallery stage loads no pages/shared/desktop.css (the app's pane does, from its
    // main.tsx), so no shared ring reaches this page at all and the outline measures 0 here.
    await focusByKey(page, BUTTON);
    expect(
      await page
        .locator(BUTTON)
        .first()
        .evaluate((element) => element.matches(":focus-visible")),
    ).toBe(true);
    await eased(page);
    const focus = await look(page);
    expect(focus.filled, "keyboard focus draws the soft pill").toBe(true);
    expect(focus.border || focus.ring, "no border or shadow ring").toBe(false);
    expect(focus.outline, "never more than a hairline").toBeLessThanOrEqual(1);
    expect(focus.outlineAlpha, "in the row's quiet ink").toBeLessThanOrEqual(0.3);

    // With that sheet in the page, as in the app, its ring is 1.5 px at 48% with `!important` and drew
    // the bright box around bare text (Leo 2026-10-21). The button narrows the two tokens the ring
    // reads, so what draws is a hairline in the row's own ink. The sheet goes in as the build emits it,
    // its `:focus-visible` gated (FOCUS-RING, scripts/postcss/focusRingGate.mjs), so its rules weigh
    // what they weigh in the app against the stage's own gated ones.
    const desktop = readFileSync(path.join(SHEETS, "../../pages/shared/desktop.css"), "utf8");
    await page.addStyleTag({ content: gateFocusVisible(desktop) });
    await focusByKey(page, BUTTON);
    await eased(page);
    const shared = await look(page);
    await page.close();
    expect(shared.filled, "the pill stays").toBe(true);
    expect(shared.outline, "the shared ring draws a 1 px hairline here").toBe(1);
    expect(shared.outlineAlpha, "at 22%, not the shared 48%").toBeCloseTo(0.22, 2);
  });

  test("Increase Contrast keeps the shared ring", () => {
    // `prefers-contrast` does not take effect in this stage (Playwright's emulation reaches the page,
    // but the gallery frame reports no-preference), so this branch is read from the CSS: the override
    // above lives in `@media not (prefers-contrast: more)`, so Increase Contrast gets desktop.css's
    // own 2 px ring untouched.
    const css = readFileSync(path.join(SHEETS, "composerLocation.css"), "utf8");
    const block = css.match(
      /@media not \(prefers-contrast: more\) \{[^}]*\.acpmux-composer-foot \.acpmux-model \.acpmux-picker-button:focus-visible \{([^}]*)\}/,
    );
    expect(block, "the quiet button's focus rule, outside Increase Contrast").not.toBeNull();
    expect(block![1]).toMatch(/--cmux-focus-ring-width\s*:\s*1px/);
    expect(block![1]).toMatch(/--cmux-focus-ring-color\s*:\s*color-mix\(in srgb, var\(--agent-text\) 22%/);
    const outside = css.match(/^\.acpmux-composer-foot \.acpmux-model \.acpmux-picker-button:focus-visible \{/m);
    expect(outside, "no copy of it outside that query").toBeNull();
  });

  test("the context ring sits on the row's grid, its glyph just before the model button", async () => {
    const page = await open("quiet-chips");
    const grid = await page.evaluate((selector) => {
      const button = document.querySelector<HTMLElement>(selector)!;
      const ring = document.querySelector<HTMLElement>(".acpmux-composer-foot .acpmux-context-ring")!;
      const glyph = ring.querySelector("svg")!.getBoundingClientRect();
      const box = button.getBoundingClientRect();
      const ringBox = ring.getBoundingClientRect();
      return {
        gap: box.left - glyph.right,
        centers: Math.abs((box.top + box.bottom) / 2 - (ringBox.top + ringBox.bottom) / 2),
      };
    }, BUTTON);
    await page.close();
    // The ring starts the right-aligned group, left of the model (composerLocation.css, the ring-left
    // rule): half its box past the glyph and the ring gap, then the button's own pill inset (#24138).
    // Close enough to read as one group, never on the button.
    expect(grid.gap, "the ring's glyph sits just before the model button").toBeLessThanOrEqual(14);
    expect(grid.gap, "and never on it").toBeGreaterThanOrEqual(2);
    expect(grid.centers, "on the buttons' center line").toBeLessThanOrEqual(0.5);
  });

  test("the model button, its labels and the mode use the composer's font, the prompt's", async () => {
    const page = await open("quiet-chips");
    const fonts = await page.evaluate(
      ({ COMPOSER_MD }) => {
        const family = (selector: string) => {
          const element = document.querySelector(selector);
          return element ? getComputedStyle(element).fontFamily : `missing ${selector}`;
        };
        return {
          token: getComputedStyle(document.documentElement).getPropertyValue("--font-ui").trim(),
          composer: family(".acpmux-composer"),
          prompt: family(COMPOSER_MD),
          button: family(".acpmux-composer-foot .acpmux-model .acpmux-picker-button"),
          name: family(".acpmux-composer-foot .acpmux-model-name"),
          effort: family(".acpmux-composer-foot .acpmux-effort .acpmux-picker-button"),
          mode: family(".acpmux-composer-foot .acpmux-access .acpmux-picker-button"),
        };
      },
      { COMPOSER_MD },
    );
    await page.close();
    const { token, ...parts } = fonts;
    // The app's UI font token (styles.css `.acpmux-composer { font-family: var(--font-ui) }`,
    // defined in pages/shared/desktop.css), not a family this surface names for itself. Compared as
    // the token resolves here, so changing the stack never reddens this.
    // getComputedStyle drops the quotes a family name does not need, so both sides are compared
    // without quotes or repeated space.
    const families = (value: string) => value.replace(/["']/g, "").replace(/\s+/g, " ").trim();
    expect(token, "the page defines the app's UI font token").not.toBe("");
    expect(families(parts.composer)).toBe(families(token));
    for (const [part, family] of Object.entries(parts)) expect(family, part).toBe(parts.composer);
  });

  /** The forms the quiet row shows: each unit's visible label, and whether its controls fit. */
  const row = (page: Page) =>
    page.evaluate(
      ({ MODEL_PICKER }) => {
        const foot = document.querySelector<HTMLElement>(".acpmux-composer-foot")!;
        const visible = (element: Element) => {
          const style = getComputedStyle(element);
          return style.position !== "absolute" && style.visibility !== "hidden" && style.display !== "none";
        };
        const label = (unit: string) =>
          [...foot.querySelectorAll<HTMLElement>(`[data-fit-part="${unit}"]`)]
            .filter(visible)
            .map((part) => part.dataset.label ?? part.textContent?.trim() ?? "")
            .join(" ");
        // In the row's order: the mode, the context ring, the model (the ring stands left of it), then
        // its effort chip, whose leading pill padding tucks up to 8 px under the model's (composerLocation.css).
        const boxes = [
          foot.querySelector(".acpmux-access .acpmux-picker-button"),
          foot.querySelector(".acpmux-context-ring"),
          foot.querySelector(MODEL_PICKER),
          foot.querySelector(".acpmux-effort .acpmux-picker-button"),
        ]
          .filter((element): element is Element => element !== null)
          .map((element) => ({ element, box: element.getBoundingClientRect() }));
        const edge = foot.getBoundingClientRect();
        const overlap = boxes.some(({ element, box }, index) => {
          if (index === 0) return false;
          const tuck = element.closest(".acpmux-effort") ? 8 : 0;
          return box.left < boxes[index - 1]!.box.right - 0.5 - tuck;
        });
        const outside = boxes.some(({ box }) => box.left < edge.left - 0.5 || box.right > edge.right + 0.5);
        const composer = document.querySelector<HTMLElement>(".acpmux-composer")!;
        const style = getComputedStyle(composer);
        return {
          composer: composer.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight),
          model: label("model"),
          effort: label("effort"),
          access: label("access"),
          steps: [...foot.attributes].filter((attribute) => attribute.name.startsWith("data-fit-")).map((a) => a.name),
          // What the model button and then the effort chip show: their visible text and drawn labels, in order.
          button: [
            ...foot.querySelectorAll<HTMLElement>(
              ".acpmux-model .acpmux-picker-button *, .acpmux-effort .acpmux-picker-button *",
            ),
          ]
            .filter((element) => visible(element) && element.getBoundingClientRect().width > 0)
            .map(
              (element) =>
                [...element.childNodes]
                  .filter((node) => node.nodeType === Node.TEXT_NODE)
                  .map((node) => node.textContent)
                  .join("") +
                (element.dataset.label && /^".+"$/.test(getComputedStyle(element, "::before").content)
                  ? element.dataset.label
                  : ""),
            )
            .join(" ")
            .replace(/\s+/g, " ")
            .trim(),
          overlap,
          outside,
          overflow: foot.scrollWidth > foot.clientWidth + 0.5,
        };
      },
      { MODEL_PICKER },
    );

  // Frame widths: the composer is SIDES (32 px) narrower (488, 414 and 328 px; 208 and 168 px). Since #24938
  // took the harness label out of the row it holds only the mode, the model button and the ring; the
  // model button also draws its provider's logo before the name (cmux#38053, about 22 px). The effort is
  // its own chip after the model (Aziz, 2026-12-15: match the iPhone composer's model and effort pickers),
  // its label 9 px from the model's where the one button drew it 4 px on, so every whole label fits a
  // 320 px composer (308 px with the one button) and the row has run out by 208 px; the widths between
  // sit near that boundary, where the fonts decide it, and are left out.
  for (const width of [520, 446, 360])
    test(`a ${width - SIDES} px composer keeps "Opus 5.5", "Medium" and the mode's name: the row has room`, async () => {
      const page = await open("quiet-chips", width);
      const shown = await row(page);
      await page.close();
      expect(shown.composer).toBe(width - SIDES);
      expect({ model: shown.model, effort: shown.effort, steps: shown.steps }).toEqual({
        model: "Opus 5.5",
        effort: "Medium",
        steps: [],
      });
      expect(shown.access.length, "the mode keeps its name").toBeGreaterThan(2);
      expect(shown.button, "the model, then its effort chip, nothing between").toBe("Opus 5.5 Medium");
      expect([shown.overlap, shown.outside, shown.overflow]).toEqual([false, false, false]);
    });

  for (const width of [240, 200])
    test(`a ${width - SIDES} px composer shortens whole units, only as the row runs out, and nothing overlaps`, async () => {
      const page = await open("quiet-chips", width);
      const shown = await row(page);
      await page.close();
      expect(shown.steps.length, "a truly narrow row takes a step").toBeGreaterThan(0);
      expect(shown.effort === "Medium" && shown.model === "Opus 5.5", "something shortened").toBe(false);
      expect(shown.button, "no dot at any fit step").not.toMatch(/[•·\u2022\u00b7\u2219\u22c5]/);
      expect([shown.overlap, shown.outside, shown.overflow]).toEqual([false, false, false]);
    });
});
