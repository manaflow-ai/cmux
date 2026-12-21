// The composer footer's plain look (Debug Settings > Pages > "Agent composer: plain footer", the host's
// `composer` event `plainFooter`, composerSettings.ts): the Claude Code desktop footer, text at rest.
// Neither look draws a pill at rest (Leo 2026-10-19: the Claude app's chips). The plain look takes
// the rest of the difference away:
//   - the model's name is muted like its effort and the permission mode (the effort is its own chip
//     after the model, the level alone with no chevron, one step back of the model's name: Aziz,
//     2026-12-15, match the iPhone composer's model and effort pickers; Leo 2026-10-20 had one
//     button name both, "Opus 5.5  Medium");
//   - the model keeps its provider's logo left of its name (cmux#38053), in its brand colors, and
//     the logo alone when the row's fit steps take the name away, so no chip is a bare chevron; the
//     mode keeps its symbol beside its label, as Codex's "(!) Full access" (Leo 2026-10-21: "symbol
//     plus its label").
//     The mode's chevron stays; the model and effort chips, as the iPhone's, draw none.
// No chip draws a fill, ring or border at rest; hover, keyboard focus and an open menu draw the
// row's wash. Labels and keyboard behavior are the same, and the row's controls never overlap.
//
// It renders the real composer (the gallery's `agent-pane.composer-row` entry, `claude-auto`: Claude
// Opus 5.5, Medium, Auto) in Chromium at three pane widths, light and dark, and turns the look off and on
// through the host's own entry point (window.cmuxAcpmuxComposer, the old host's `composer` script).
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { MODEL_PICKER, PLUS_PICKER } from "../src/agent-session/acpmux/composerSelectors";

type Chip = {
  name: string;
  left: number;
  right: number;
  height: number;
  background: string;
  shadow: string;
  border: string;
  color: string;
  /** The chip's label text, shown or stepped down. */
  label: string;
  /** Whether a leading icon (the model's mark, the mode's lock) draws. */
  leadingIcon: boolean;
  chevron: boolean;
  /** The model's name color. */
  nameColor?: string;
  /** The ink of the label the button draws (its first shown span): the effort chip's level. */
  labelColor?: string;
  /** The model's effort detail color (its own --agent-muted ink). */
  detailColor?: string;
  /** The leading icon's paint (an SVG's computed fill), and which provider's logo it is. */
  iconFill?: string;
  iconAgent?: string;
};
type Row = {
  /** Whether the model's name (any form) and the mode's label draw: the row's fit steps
   *  (composerRowFit.ts, data-fit-<unit> and the composer's container queries) take them away. */
  modelLabel: boolean;
  accessLabel: boolean;
  look: string;
  content: { left: number; right: number };
  modeAlignment: { actual: number; expected: number };
  viewportWidth: number;
  chips: Chip[];
  boxes: Chip[];
};

await requireBrowserLane("composer-footer-plain.test.ts", async () => {
  /** The composer's pickers, passed into the page function that measures the row. */
  type Pickers = { MODEL_PICKER: string; PLUS_PICKER: string };
  const PICKERS: Pickers = { MODEL_PICKER, PLUS_PICKER };
  /** Runs in the page: the footer's chips and every control's box. */
  function measure({ MODEL_PICKER, PLUS_PICKER }: Pickers): Row {
    // The chips stay in the quiet row under the box in either look (ComposerFoot.tsx).
    const bar =
      document.querySelector<HTMLElement>(".acpmux-composer-foot") ??
      document.querySelector<HTMLElement>(".acpmux-composer-bar")!;
    const shown = (element: Element) => {
      for (let node: Element | null = element; node && node !== bar; node = node.parentElement) {
        const css = getComputedStyle(node);
        if (css.display === "none" || css.visibility !== "visible") return false;
      }
      const rect = element.getBoundingClientRect();
      return rect.width > 0 && rect.height > 0;
    };
    const read = (name: string, selector: string, chevroned = true): Chip[] => {
      const element = bar.querySelector<HTMLElement>(selector);
      if (!element || !shown(element)) return [];
      const css = getComputedStyle(element);
      const rect = element.getBoundingClientRect();
      const icons = [...element.querySelectorAll("svg")];
      const chevron = chevroned ? icons.at(-1) : undefined;
      const leading = icons.find((icon) => icon !== chevron);
      // The model's name as drawn: its full name, or the family form once the row steps it down.
      const modelName =
        [...element.querySelectorAll(".acpmux-model-name, .acpmux-model-short")].find(shown) ??
        element.querySelector(".acpmux-model-name");
      const detail = [...element.querySelectorAll(".acpmux-model-detail")].find(shown);
      const labelSpan = [...element.querySelectorAll(":scope > span")].find(shown);
      return [
        {
          name,
          left: rect.left,
          right: rect.right,
          height: rect.height,
          background: css.backgroundColor,
          shadow: css.boxShadow,
          border: css.borderTopWidth,
          color: css.color,
          label: [...element.querySelectorAll("span")].map((span) => span.textContent?.trim() ?? "").join(" "),
          leadingIcon: !!leading && shown(leading),
          chevron: !!chevron && shown(chevron),
          ...(modelName ? { nameColor: getComputedStyle(modelName).color } : {}),
          ...(detail ? { detailColor: getComputedStyle(detail).color } : {}),
          ...(labelSpan ? { labelColor: getComputedStyle(labelSpan).color } : {}),
          ...(leading ? { iconFill: getComputedStyle(leading).fill, iconAgent: leading.dataset.agent ?? "" } : {}),
        },
      ];
    };
    const style = getComputedStyle(bar);
    const barRect = bar.getBoundingClientRect();
    const boxRect = bar.closest(".acpmux-composer")?.querySelector(".acpmux-composer-box")?.getBoundingClientRect();
    const access = bar.querySelector<HTMLElement>(".acpmux-access");
    const modeStart = parseFloat(access ? getComputedStyle(access).marginInlineStart : "0") || 0;
    const chips = [
      ...read("model", MODEL_PICKER, false),
      ...read("effort", ".acpmux-effort .acpmux-picker-button", false),
      ...read("mode", ".acpmux-access-trigger"),
    ];
    const boxes = [
      ...read("plus", PLUS_PICKER),
      ...chips,
      ...read("mic", ".acpmux-mic"),
      ...read("send", ".acpmux-send"),
    ].sort((a, b) => a.left - b.left);
    return {
      modelLabel: [...bar.querySelectorAll('.acpmux-model [data-fit-part="model"]')].some(shown),
      accessLabel: [...bar.querySelectorAll('.acpmux-access-trigger [data-fit-part="access"]')].some(shown),
      look: bar.dataset.footerLook ?? "",
      content: {
        // The existing -5 px mode margin aligns its icon with + and may cross the footer box,
        // but it must still remain inside the composer card.
        left: Math.min(barRect.left + parseFloat(style.paddingLeft), boxRect?.left ?? barRect.left),
        right: Math.max(barRect.right - parseFloat(style.paddingRight), boxRect?.right ?? barRect.right),
      },
      chips,
      boxes,
      modeAlignment: {
        actual: chips.find((each) => each.name === "mode")?.left ?? 0,
        expected: barRect.left + parseFloat(style.paddingLeft) + modeStart,
      },
      viewportWidth: window.innerWidth,
    };
  }

  setDefaultTimeout(180_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("composer-footer-plain: skipping (run `bunx playwright install chromium`)");
    describe.skip("composer footer plain look", () => test("chromium", () => {}));
    return;
  }
  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  const stageURL = (scheme: string) =>
    `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}${galleryFrame("agent-pane.composer-row", { variant: "claude-auto", theme: scheme === "light" ? "Apple System Colors Light" : "Apple System Colors" })}`;

  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    browser = await chromium.launch({ headless: true });
    // Warm the stage once: the first load can run Vite's dependency optimizer and reload mid-compile.
    await warmGalleryFrame(vite, "agent-pane.composer-row", { browser, params: { variant: "claude-auto" } });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  /** Two frames, then every running transition done (the pills ease their background). */
  const settle = (page: Page) =>
    page.evaluate(async () => {
      await new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done)));
      const finite = document
        .getAnimations()
        .filter((animation) => Number.isFinite(Number(animation.effect?.getComputedTiming().endTime)));
      await Promise.all(finite.map((animation) => animation.finished.catch(() => undefined)));
    });

  /** The composer row; reduced motion, so a hover or the look applies at once. */
  const open = async (width: number, scheme: string) => {
    const page = await browser!.newPage({ viewport: { width, height: 300 }, reducedMotion: "reduce" });
    await page.goto(stageURL(scheme));
    await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
    // The level's own chip after the model (Aziz, 2026-12-15: match the iPhone composer's model and effort pickers).
    await page.locator(".acpmux-effort .acpmux-picker-button:visible").first().waitFor();
    await page.evaluate(() => document.fonts.ready);
    await settle(page);
    return page;
  };
  /** The host's `composer` event, as the old host's script delivers it. */
  const plain = async (page: Page, on: boolean) => {
    await page.evaluate((value) => window.cmuxAcpmuxComposer?.({ plainFooter: value }), on);
    await settle(page);
  };

  const CLEAR = "rgba(0, 0, 0, 0)";
  const chip = (row: Row, name: string) => row.chips.find((each) => each.name === name);
  /** No control overlaps, crosses the composer card or clips at the viewport edge. */
  const overlaps = (row: Row) => {
    const problems: string[] = [];
    row.boxes.forEach((box, index) => {
      const next = row.boxes[index + 1];
      // The effort chip tucks its leading pill padding under the model's (composerLocation.css, the
      // neighbouring-chips rule), so their labels stay 9 px apart: the pills may share up to 8 px.
      const tuck = box.name === "model" && next?.name === "effort" ? 8 : 0;
      if (next && box.right > next.left + 0.5 + tuck)
        problems.push(`${box.name} overlaps ${next.name} by ${(box.right - next.left).toFixed(1)} px`);
      if (box.left < row.content.left - 0.5 || box.right > row.content.right + 0.5)
        problems.push(`${box.name} leaves the composer card`);
      if (box.left < -0.5 || box.right > row.viewportWidth + 0.5)
        problems.push(`${box.name} clips at the viewport edge`);
    });
    if (row.modeAlignment.actual && Math.abs(row.modeAlignment.actual - row.modeAlignment.expected) > 1)
      problems.push("mode no longer follows its intentional footer alignment margin");
    return problems;
  };

  // The fit follows the footer in either look, including when the plain styling is off.
  test("live footer setting change refits a near-capacity row", async () => {
    const page = await open(300, "light");
    await plain(page, false);
    await settle(page);
    const before = await page.evaluate(measure, PICKERS);
    await plain(page, true);
    await settle(page);
    const after = await page.evaluate(measure, PICKERS);
    const problems = overlaps(after);
    await page.close();
    expect(before.look).toBe("");
    expect(after.look).toBe("plain");
    expect(problems).toEqual([]);
    expect(
      after.boxes.every((box) => box.left >= after.content.left - 0.5 && box.right <= after.content.right + 0.5),
    ).toBe(true);
  });

  test("off after mount, the footer still fits as the pane narrows", async () => {
    const page = await open(760, "light");
    await plain(page, false);
    const fit = () =>
      page.evaluate(() => {
        const bar = document.querySelector<HTMLElement>(".acpmux-composer-foot")!;
        return [...bar.attributes]
          .filter(({ name }) => name.startsWith("data-fit-"))
          .map(({ name, value }) => `${name}=${value}`)
          .sort()
          .join(" ");
      });
    const wide = await fit();
    await page.setViewportSize({ width: 300, height: 300 });
    await settle(page);
    const narrow = await fit();
    await page.close();
    expect(narrow).not.toBe(wide);
  });

  for (const width of [760, 480, 340])
    for (const scheme of ["light", "dark"]) {
      test(`at ${width} px (${scheme}): plain by default; off, the chips draw as before`, async () => {
        const page = await open(width, scheme);
        // The plain look is the default (#22050, DEFAULT_COMPOSER.plainFooter); the host's
        // `composer` event turns it off.
        const initial = await page.evaluate(measure, PICKERS);
        await plain(page, false);
        const row = await page.evaluate(measure, PICKERS);
        await page.close();
        console.log(
          JSON.stringify({
            width,
            scheme,
            look: "off",
            model: row.modelLabel,
            access: row.accessLabel,
            chips: row.chips,
          }),
        );
        expect(initial.look).toBe("plain");
        expect(row.look).toBe("");
        const model = chip(row, "model")!;
        expect(model.leadingIcon).toBe(true);
        // Off, the name keeps the text ink, apart from the button's muted effort.
        expect(model.nameColor).not.toBe(model.color);
        expect(chip(row, "mode")!.leadingIcon).toBe(true);
        // No pill at rest in the default look either: the label, and the mode's chevron.
        for (const each of row.chips) {
          expect({ name: each.name, background: each.background }).toEqual({ name: each.name, background: CLEAR });
          expect({ name: each.name, chevron: each.chevron }).toEqual({
            name: each.name,
            chevron: each.name === "mode",
          });
        }
        // The effort is its own chip after the model, naming the level; the model chip names no level.
        expect(chip(row, "effort")?.label).toContain("Medium");
        expect(model.label).not.toContain("Medium");
        expect(chip(row, "effort")!.left).toBeGreaterThanOrEqual(model.right - 8);
        expect(overlaps(row)).toEqual([]);
      });

      test(`at ${width} px (${scheme}): on, plain text at rest, same labels, no overlap`, async () => {
        const page = await open(width, scheme);
        await plain(page, false);
        const before = await page.evaluate(measure, PICKERS);
        await plain(page, true);
        const row = await page.evaluate(measure, PICKERS);
        await plain(page, false);
        const back = await page.evaluate(measure, PICKERS);
        await page.close();
        console.log(
          JSON.stringify({
            width,
            scheme,
            look: "on",
            model: row.modelLabel,
            access: row.accessLabel,
            chips: row.chips,
          }),
        );
        const problems: string[] = [];
        if (row.look !== "plain") problems.push(`the bar's look is "${row.look}", not "plain"`);
        for (const each of row.chips) {
          if (each.background !== CLEAR) problems.push(`${each.name} has a fill at rest: ${each.background}`);
          if (each.shadow !== "none") problems.push(`${each.name} has a ring at rest: ${each.shadow}`);
          if (each.border !== "0px") problems.push(`${each.name} has a border at rest: ${each.border}`);
          const was = chip(before, each.name);
          if (was?.label !== each.label) problems.push(`${each.name}'s label changed: ${was?.label} → ${each.label}`);
          if (was && Math.abs(was.height - each.height) > 0.5) problems.push(`${each.name}'s height changed`);
          if (each.name === "mode" && !each.chevron) problems.push(`${each.name} lost its chevron`);
          if (each.name !== "mode" && each.chevron) problems.push(`${each.name} draws a chevron`);
        }
        // Muted: the name draws in the button's own quiet ink, and its effort one step back of it
        // (#24151, Leo 2026-10-21: "Opus 5.5 Medium", the effort in secondary ink).
        const model = chip(row, "model");
        const muted = model?.color;
        if (model?.nameColor !== muted) problems.push(`the model name ${model?.nameColor} is not muted (${muted})`);
        const effort = chip(row, "effort");
        if (!effort) problems.push("no effort chip after the model");
        // The effort chip rests in the row's one ink; its level draws the step back (Aziz, 2026-12-15:
        // match the iPhone composer's model and effort pickers).
        const effortInk = effort?.labelColor ?? effort?.color;
        if (effort && effortInk === model?.nameColor)
          problems.push(`the effort ${effortInk} is not one step back of the model name`);
        // The provider's logo left of the model's name (cmux#38053): the fixture is Claude Opus 5.5, so
        // Claude's logo, in its brand color (not the chip's grey ink), before the name, at every width.
        if (!model?.leadingIcon) problems.push("the model chip draws no provider logo");
        if (model?.iconAgent !== "claude")
          problems.push(`the model chip's logo is "${model?.iconAgent}", not Claude's`);
        if (model?.iconFill === model?.color)
          problems.push(`the model's logo is drawn in the chip's ink ${model?.color}, not its brand color`);
        const mode = chip(row, "mode");
        if (!mode?.leadingIcon) problems.push("the mode chip lost its symbol");
        problems.push(...overlaps(row));
        if (back.look !== "" || JSON.stringify(back.chips) !== JSON.stringify(before.chips))
          problems.push("turning the look off does not draw the chips as before");
        expect(problems).toEqual([]);
      });

      test(`at ${width} px (${scheme}): on, hover, keyboard focus and an open menu draw the wash`, async () => {
        const page = await open(width, scheme);
        await plain(page, true);
        const wash = async (name: string) =>
          (await page.evaluate(measure, PICKERS)).chips.find((each) => each.name === name)!;
        const problems: string[] = [];
        for (const [name, selector] of [
          ["model", MODEL_PICKER],
          ["mode", ".acpmux-access-trigger"],
        ] as const) {
          await page.hover(selector);
          await settle(page);
          if ((await wash(name)).background === CLEAR) problems.push(`${name} draws no wash on hover`);
          await page.mouse.move(1, 1);
          await settle(page);
        }
        // Keyboard focus: Tab from the prompt walks the box's controls, then the quiet row's, and
        // reaches the model chip.
        await page
          .locator(".acpmux-composer-box [contenteditable='true'], .acpmux-composer-box textarea")
          .first()
          .focus();
        const path: string[] = [];
        let focused = false;
        for (let step = 0; step < 10 && !focused; step++) {
          await page.keyboard.press("Tab");
          await settle(page);
          const at = await page.evaluate(() => {
            const active = document.activeElement as HTMLElement | null;
            return {
              model: active?.matches(".acpmux-model .acpmux-picker-button:focus-visible") === true,
              name: active ? `${active.tagName.toLowerCase()}.${[...active.classList].join(".")}` : "none",
            };
          });
          path.push(at.name);
          focused = at.model;
        }
        if (!focused)
          problems.push(`Tab from the prompt never gives the model chip keyboard focus: ${path.join(" → ")}`);
        else if ((await wash("model")).background === CLEAR) problems.push("model draws no wash with keyboard focus");
        // An open menu: the permission mode's.
        await page.click(".acpmux-access-trigger");
        await page.locator(".acpmux-access-trigger[aria-expanded='true']").waitFor();
        await page.mouse.move(1, 1);
        await settle(page);
        if ((await wash("mode")).background === CLEAR) problems.push("mode draws no wash while its menu is open");
        await page.keyboard.press("Escape");
        await page.close();
        expect(problems).toEqual([]);
      });
    }
});
