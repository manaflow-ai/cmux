// A reply's footer: its buttons, on the prose's left edge, then its age; the whole row hidden at rest
// and shown while the pointer is on the turn, as Claude Code desktop's (Leo, 2026-11-22: "claude
// hides buttons until you hover over the relevant area of a turn response ... and you hover and you
// get the timing ... i think we go with claude code here. idk when we decided to always show all
// buttons always. let's not"). Showing it moves nothing: its line is kept at rest.
//
// Leo, 2026-11-02: "this should not be placed in front of the copy/whatever buttons. those buttons
// should always just be there left aligned"; "i should be able to see the copy buttons on your
// responses when your things end"; and on ChatGPT's row: "notice how on hover it reveals the exact
// timestamp. let's follow those."
//
// In gallery entry agent-pane.transcript-row-alignment, light and dark:
// - `footer` (the pointer on the first turn's footer): every footer's first element is its button
//   group, and its first glyph's box (the 16px icon box, design/grid.md 5.5) starts on the prose's
//   left edge, and every footer draws its age after its buttons;
// - `finished` (a finished chat): at rest every earlier footer's row is hidden and the last one shows
//   its buttons without its age (Lucas, 2026-11-26); pointed at, the age shows, and neither the
//   buttons nor any transcript row moves.
//
// CMUX_REPLY_FOOTER_ARTIFACT_DIR=DIR (or fast-checks' FAST_CHECKS_OUT) also writes 2x stills of the
// last reply and its footer, at rest and pointed at, in each theme.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { mkdir } from "node:fs/promises";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("reply-footer.test.ts", async () => {
  setDefaultTimeout(240_000);
  const ENTRY = "agent-pane.transcript-row-alignment";
  const THEMES = [
    { name: "Apple System Colors Light", file: "light" },
    { name: "Catppuccin Mocha", file: "dark" },
  ];
  /** How far apart two edges may be, in CSS px. */
  const TOLERANCE = 0.5;

  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    describe.skip("reply footer", () => test("browser", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser;

  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(vite, ENTRY, { browser, params: { variant: "finished" } });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const open = async (variant: string, theme: string, entry = ENTRY): Promise<Page> => {
    const page = await browser.newPage({ viewport: { width: 900, height: 1200 }, deviceScaleFactor: 2 });
    const port = (vite!.httpServer!.address() as { port: number }).port;
    await page.goto(
      `http://127.0.0.1:${port}${galleryFrame(entry, { variant, width: 720, theme, reducedMotion: "true" })}`,
    );
    await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1", undefined, {
      timeout: 120_000,
    });
    await page.evaluate(() => document.fonts.ready);
    return page;
  };

  const artifacts = process.env.CMUX_REPLY_FOOTER_ARTIFACT_DIR ?? process.env.FAST_CHECKS_OUT;
  /** A 2x still of the chat's last reply and its footer, with room around them. */
  const still = async (page: Page, name: string) => {
    if (!artifacts) return;
    const box = await page.evaluate(() => {
      const footer = document.querySelector(".acpmux-row--final-footer")!.getBoundingClientRect();
      const replies = [...document.querySelectorAll(".acpmux-row.acpmux-assistant")];
      const reply = replies.at(-1)!.getBoundingClientRect();
      const top = Math.max(0, reply.top - 24);
      return { x: Math.max(0, reply.left - 24), y: top, width: reply.width + 48, height: footer.bottom + 32 - top };
    });
    await mkdir(artifacts, { recursive: true });
    await page.screenshot({ path: path.join(artifacts, `reply-footer-${name}.png`), clip: box });
  };

  type Footer = {
    first: string;
    glyph: number | undefined;
    detail: string | null;
    buttons: number[];
    lastButtonRight: number;
    actionsOpacity: number;
    time: { left: number; opacity: number } | undefined;
  };

  /** Each turn footer's row, measured from its transcript row's left edge (the prose's). */
  const footers = (page: Page, scope = ".acpmux-turnSummary"): Promise<Footer[]> =>
    page.evaluate((scope) => {
      const found: Footer[] = [];
      for (const row of document.querySelectorAll<HTMLElement>(scope)) {
        const actions = row.querySelector<HTMLElement>(".cv-turn-actions:not(.cv-turn-actions--empty)");
        const line = actions?.querySelector(".cv-turn-footer-row");
        if (!actions || !line) continue;
        const left = row.getBoundingClientRect().left;
        const group = line.querySelector(".cv-turn-action-group");
        const glyph = group?.querySelector(".cv-iconbtn svg");
        const buttons = [...(group?.querySelectorAll(".cv-iconbtn") ?? [])];
        const time = line.querySelector<HTMLElement>(".cv-turn-time");
        found.push({
          first: line.firstElementChild?.className ?? "",
          glyph: glyph ? glyph.getBoundingClientRect().left - left : undefined,
          // The tooltip's two lines: the exact time (title), then the turn's time and tokens.
          detail: time
            ? [time.getAttribute("title"), time.getAttribute("data-tooltip-detail")].filter(Boolean).join(" · ")
            : null,
          buttons: buttons.map((button) => button.getBoundingClientRect().left - left),
          lastButtonRight: buttons.length ? buttons.at(-1)!.getBoundingClientRect().right - left : 0,
          actionsOpacity: Number(getComputedStyle(actions).opacity),
          time: time
            ? { left: time.getBoundingClientRect().left - left, opacity: Number(getComputedStyle(time).opacity) }
            : undefined,
        });
      }
      return found;
    }, scope);

  for (const theme of THEMES) {
    test(`a footer's buttons come first, the first glyph on the prose's left edge (${theme.name})`, async () => {
      const page = await open("footer", theme.name);
      try {
        await page.locator(".acpmux-turnSummary .cv-turn-action-group").first().waitFor();
        const measured = await footers(page);
        console.log(`REPLY_FOOTER ${theme.file} footer ${JSON.stringify(measured)}`);
        // Every footer's age comes after its buttons (Leo, 2026-11-22: "you hover and you get the
        // timing ["4 minutes ago" next to copy/fork/pin/speaker]").
        expect(measured.length).toBeGreaterThan(1);
        for (const footer of measured) {
          expect(footer.time).toBeDefined();
          expect(footer.time!.left).toBeGreaterThanOrEqual(footer.lastButtonRight - TOLERANCE);
        }
        for (const footer of measured) {
          expect(footer.first).toContain("cv-turn-action-group");
          expect(footer.glyph).toBeDefined();
          expect(
            Math.abs(footer.glyph!),
            `first glyph at ${footer.glyph}px, not on the prose's edge`,
          ).toBeLessThanOrEqual(TOLERANCE);
        }
        expect(await page.locator(".cv-turn-summary").count()).toBe(0);
      } finally {
        await page.close();
      }
    });

    test(`a reply's row is hidden at rest and shows with its age on hover, moving nothing (${theme.name})`, async () => {
      const page = await open("finished", theme.name);
      try {
        const last = ".acpmux-turnSummary.acpmux-row--final-footer";
        await page.locator(`${last} .cv-turn-action-group`).waitFor();
        await page.mouse.move(1, 1);
        const [rest] = await footers(page, last);
        console.log(`REPLY_FOOTER ${theme.file} rest ${JSON.stringify(rest)}`);
        await still(page, `${theme.file}-rest`);
        expect(rest, "the chat's last footer").toBeDefined();
        expect(rest!.buttons.length).toBeGreaterThan(0);
        // The chat's last turn keeps its buttons shown at rest (Lucas, 2026-11-26); its age shows on
        // hover only.
        expect(rest!.actionsOpacity).toBe(1);
        expect(rest!.time).toBeDefined();
        expect(rest!.time!.opacity).toBe(0);
        expect(Math.abs(rest!.glyph!)).toBeLessThanOrEqual(TOLERANCE);
        // Every transcript row's box at rest: hovering must not move or resize any of them.
        const boxes = () =>
          page.evaluate(() =>
            [...document.querySelectorAll<HTMLElement>("article.acpmux-row")].map((row) => {
              const box = row.getBoundingClientRect();
              return [Math.round(box.top * 2) / 2, Math.round(box.height * 2) / 2];
            }),
          );
        const restBoxes = await boxes();
        // Pointing at the reply's text (the turn's response area), not the row itself, reveals it.
        const replies = page.locator(".acpmux-row.acpmux-assistant");
        await replies.nth((await replies.count()) - 1).hover();
        await page.waitForFunction(
          (selector) => getComputedStyle(document.querySelector(`${selector} .cv-turn-time`)!).opacity === "1",
          last,
        );
        const [hover] = await footers(page, last);
        console.log(`REPLY_FOOTER ${theme.file} hover ${JSON.stringify(hover)}`);
        await still(page, `${theme.file}-hover`);
        expect(hover!.actionsOpacity).toBe(1);
        expect(hover!.time?.opacity).toBe(1);
        expect(hover!.time!.left).toBeGreaterThanOrEqual(hover!.lastButtonRight - TOLERANCE);
        expect(hover!.buttons).toEqual(rest!.buttons);
        expect(await boxes(), "no transcript row moves when the row shows").toEqual(restBoxes);
        // Keyboard focus inside the turn shows the row too, its age included.
        await page.mouse.move(1, 1);
        // A key earns :focus-visible (src/ui/focusModality.ts), then focus lands in the row.
        await page.keyboard.press("Shift");
        await page.locator(`${last} .cv-turn-action-group .cv-iconbtn`).first().focus();
        const [focused] = await footers(page, last);
        expect(focused!.actionsOpacity).toBe(1);
        expect(focused!.time?.opacity).toBe(1);
        await page.evaluate(() => (document.activeElement as HTMLElement | null)?.blur());
        // Earlier footers are hidden at rest too.
        const earlier = await footers(
          page,
          ".acpmux-turnSummary:not(.acpmux-row--final-footer):not(:has(.cv-turn-actions--empty))",
        );
        expect(earlier.length).toBeGreaterThan(0);
        for (const footer of earlier) {
          expect(footer.actionsOpacity).toBe(0);
          expect(footer.time?.opacity ?? 0).toBe(0);
        }
      } finally {
        await page.close();
      }
    });
    // Whether the last turn ended on a reply (`finished`) or on a run of commands (`finished-work`),
    // its row (shown at rest, the last turn's, since Lucas, 2026-11-26) sits one --grid-gap-footer under
    // the turn's last line, and is its 32 line alone: no blank band between the turn's last line and
    // the buttons.
    for (const variant of ["finished", "finished-work"]) {
      test(`a finished chat's last turn keeps its row's line, 8 under its last line (${variant}, ${theme.name})`, async () => {
        const page = await open(variant, theme.name);
        try {
          const last = ".acpmux-turnSummary.acpmux-row--final-footer";
          await page.locator(`${last} .cv-turn-action-group .cv-iconbtn`).first().waitFor();
          await page.mouse.move(1, 1);
          const [rest] = await footers(page, last);
          expect(rest, "the chat's last footer has a row").toBeDefined();
          expect(rest!.buttons.length).toBeGreaterThan(0);
          expect(rest!.actionsOpacity).toBe(1);
          expect(Math.abs(rest!.glyph!)).toBeLessThanOrEqual(TOLERANCE);
          const geometry = await page.evaluate((selector) => {
            const length = (name: string) => {
              const probe = document.createElement("div");
              probe.style.height = `var(${name})`;
              document.body.append(probe);
              const height = probe.getBoundingClientRect().height;
              probe.remove();
              return height;
            };
            const footer = document.querySelector<HTMLElement>(selector)!;
            const actions = footer.querySelector<HTMLElement>(".cv-turn-actions")!.getBoundingClientRect();
            const box = footer.getBoundingClientRect();
            const aboveRow = [...document.querySelectorAll<HTMLElement>("article.acpmux-row")]
              .filter((row) => row !== footer && row.getBoundingClientRect().height > 0)
              .filter((row) => row.getBoundingClientRect().bottom <= box.top + 0.5)
              .sort((a, b) => b.getBoundingClientRect().bottom - a.getBoundingClientRect().bottom)[0]!;
            const above = aboveRow.getBoundingClientRect();
            // Under a closed "Worked for" line the row's own room under its rule stands in for the 8,
            // so the stack adds none (transcriptGrid.ts MARK_WORKED, #37727).
            const worked = aboveRow.querySelector(".cv-worked.has-divider") !== null;
            return {
              gap: actions.top - above.bottom,
              footerGap: worked ? 0 : length("--grid-gap-footer"),
              worked,
              rowHeight: box.height,
              actionsHeight: actions.height,
              control: length("--grid-transcript-footer-control"),
            };
          }, last);
          console.log(`REPLY_FOOTER ${theme.file} ${variant} geometry ${JSON.stringify(geometry)}`);
          expect(Math.abs(geometry.gap - geometry.footerGap)).toBeLessThanOrEqual(TOLERANCE);
          expect(Math.abs(geometry.actionsHeight - geometry.control)).toBeLessThanOrEqual(TOLERANCE);
          expect(Math.abs(geometry.rowHeight - geometry.control)).toBeLessThanOrEqual(TOLERANCE);
          await still(page, `${theme.file}-${variant}`);
        } finally {
          await page.close();
        }
      });
    }
    test(`a stopped turn resumes from the composer, with no footer Continue (${theme.name})`, async () => {
      const page = await open("turn-stopped", theme.name, "agent-pane.transcript");
      try {
        const button = page.locator('.acpmux-composer button[aria-label="Resume"]');
        await button.waitFor({ timeout: 10_000 });
        expect(await page.locator(".cv-turn-continue").count()).toBe(0);
        expect(await button.locator('[data-icon="action.resume"]').count()).toBe(1);
        await still(page, `${theme.file}-stopped-after`);
      } finally {
        await page.close();
      }
    });

    for (const variant of ["footer-before", "footer-chosen", "footer-roomy"]) {
      test(`captures the stopped footer gallery arm (${variant}, ${theme.name})`, async () => {
        const page = await open(variant, theme.name, "agent-pane.stopped-turn");
        try {
          await page.locator('.acpmux-composer button[aria-label="Resume"]').waitFor({ timeout: 10_000 });
          expect(await page.locator(".cv-turn-continue").count()).toBe(0);
          await still(page, `${theme.file}-${variant}`);
        } finally {
          await page.close();
        }
      });
    }
  }
});
