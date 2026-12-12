// Tool-call rows read one way across the transcript (Leo, 2026-11-03: "i think we ought to audit the
// whole tool call/notice/send and recieve message styling"; design/chat-transcript.md "One row
// grammar" and "Grouped steps"). Measured in Chromium over gallery scenes, light and dark:
// - a failed call draws no failure word: the word stays for screen readers only, out of the row's
//   flow, and the cut label keeps the whole line (agent-pane.tool-errors#long-label; Codex parity);
// - a failed Read step and a failed command step both say "Failed" to a screen reader, and draw
//   nothing (agent-pane.tool-errors#failed-step-mixed);
// - an opened lead thought reads its own first line with its chevron right after the line
//   (agent-pane.claude-desktop-organization#shared; cmux#27896 parked it at the row's far edge);
// - an inner step under the pointer shows its chevron and lights its words, never its glyph
//   (agent-pane.claude-desktop-organization#step-hover; Codex parity);
// - a sub-session line still working draws no spinner, shimmers its title, and its harness mark is
//   the received rows' 12px (agent-pane.long-report#lead-finished-working; cmux#32927).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("transcript-tool-row-consistency.test.ts", async () => {
  setDefaultTimeout(240_000);
  const THEMES = [
    { name: "Apple System Colors Light", file: "light" },
    { name: "Catppuccin Mocha", file: "dark" },
  ];

  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    describe.skip("transcript tool row consistency", () => test("browser", () => {}));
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
    for (const [entry, variant] of [
      ["agent-pane.tool-errors", "long-label"],
      ["agent-pane.claude-desktop-organization", "shared"],
      ["agent-pane.long-report", "lead-finished-working"],
    ] as const)
      await warmGalleryFrame(vite, entry, { browser, params: { variant }, timeoutMs: 200_000 });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const open = async (entry: string, variant: string, theme: string, width = 420): Promise<Page> => {
    const page = await browser.newPage({ viewport: { width: width + 40, height: 1100 }, deviceScaleFactor: 2 });
    const port = (vite!.httpServer!.address() as { port: number }).port;
    await page.goto(`http://127.0.0.1:${port}${galleryFrame(entry, { variant, width, theme, reducedMotion: "true" })}`);
    await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1", undefined, {
      timeout: 120_000,
    });
    await page.evaluate(() => document.fonts.ready);
    return page;
  };

  for (const theme of THEMES) {
    test(`a failed call draws its failure word on its row (${theme.file})`, async () => {
      const page = await open("agent-pane.tool-errors", "long-label", theme.name);
      try {
        const rows = await page.evaluate(() =>
          [...document.querySelectorAll<HTMLElement>(".cv-tool > .cv-tool__failed")].map((word) => {
            const style = getComputedStyle(word);
            return {
              word: word.textContent!.trim().length > 0,
              position: style.position,
              clip: style.clipPath,
              cut: (() => {
                const text = word.parentElement!.querySelector<HTMLElement>(".cv-tool__text")!;
                return text.scrollWidth > text.clientWidth;
              })(),
            };
          }),
        );
        expect(rows.length).toBeGreaterThanOrEqual(3);
        for (const row of rows)
          // Drawn in the row's flow (Leo, 2026-11-29: failed commands' folds read "weird" with it hidden).
          expect(row).toEqual({ word: true, position: "static", clip: "none", cut: true });
      } finally {
        await page.close();
      }
    });

    test(`a failed Read and a failed command step both say "Failed" on their rows (${theme.file})`, async () => {
      const page = await open("agent-pane.tool-errors", "failed-step-mixed", theme.name, 760);
      try {
        const tags = await page.evaluate(() =>
          [
            ...document.querySelectorAll<HTMLElement>(
              // The failed Read is its own row (reads never group since 2026-11-17); the command a step.
              ".acpmux-row .cv-tool > .cv-tool__failed, .acpmux-row .cv-command > .cv-command__failed",
            ),
          ].map((tag) => ({
            text: tag.textContent!.trim(),
            position: getComputedStyle(tag).position,
            clip: getComputedStyle(tag).clipPath,
          })),
        );
        expect(tags.length).toBe(2);
        for (const tag of tags) {
          expect(tag.text.toLowerCase()).toBe("failed");
          expect(tag.position).toBe("static");
          expect(tag.clip).toBe("none");
        }
      } finally {
        await page.close();
      }
    });

    test(`an opened failed tool row aligns "Failed" with its title and keeps Input labels clear of values (${theme.file})`, async () => {
      const page = await open("agent-pane.tool-errors", "failed-input-opened", theme.name, 760);
      try {
        for (const scale of [1, 1.5]) {
          await page.evaluate(
            (s) => document.documentElement.style.setProperty("--cmux-chat-text-scale", String(s)),
            scale,
          );
          await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
          const measured = await page.evaluate(() => {
            const row = document.querySelector<HTMLElement>('.cv-tool.is-whole-open[aria-expanded="true"]')!;
            const text = row.querySelector<HTMLElement>(".cv-tool__text")!;
            const failed = row.querySelector<HTMLElement>(".cv-tool__failed")!;
            const chevron = row.querySelector<HTMLElement>(".cv-tool__chevron")!;
            const textRect = (el: HTMLElement) => {
              const range = document.createRange();
              range.selectNodeContents(el);
              return range.getClientRects()[0] ?? range.getBoundingClientRect();
            };
            const tBox = textRect(text);
            const fBox = textRect(failed);
            const cBox = chevron.getBoundingClientRect();
            const fields = [...document.querySelectorAll<HTMLElement>(".cv-tool-detail__field")].map((field) => {
              const key = field.querySelector<HTMLElement>(".cv-tool-detail__key")!;
              const val = field.querySelector<HTMLElement>(".cv-tool-detail__value")!;
              const kr = textRect(key);
              const vr = val.getBoundingClientRect();
              return {
                key: key.textContent?.trim(),
                clearance: vr.top - kr.bottom,
              };
            });
            return {
              failedMidDelta: Math.abs((fBox.top + fBox.bottom) / 2 - (tBox.top + tBox.bottom) / 2),
              chevronMidDelta: Math.abs((cBox.top + cBox.bottom) / 2 - (tBox.top + tBox.bottom) / 2),
              fields,
            };
          });
          expect(measured.failedMidDelta).toBeLessThanOrEqual(1);
          expect(measured.chevronMidDelta).toBeLessThanOrEqual(1);
          expect(measured.fields.length).toBeGreaterThanOrEqual(2);
          for (const field of measured.fields) expect(field.clearance).toBeGreaterThanOrEqual(1);
        }
      } finally {
        await page.close();
      }
    });

    test(`an opened lead thought reads its first line with the chevron right after it (${theme.file})`, async () => {
      const page = await open("agent-pane.claude-desktop-organization", "shared", theme.name, 760);
      try {
        const thought = page.locator(".cv-step.is-lead .cv-step-thought");
        expect(await thought.getAttribute("aria-expanded")).toBe("false");
        await thought.click();
        await page.locator(".cv-step.is-lead .cv-step-thought__body").waitFor();
        const lead = await page.evaluate(() => {
          const button = document.querySelector<HTMLElement>(".cv-step.is-lead .cv-step-thought")!;
          const label = button.querySelector<HTMLElement>(".cv-tool__text")!;
          // The line's box: a first line that wraps runs to the row's end, and the chevron follows it.
          const words = label.getBoundingClientRect();
          const glyph = button.querySelector(".cv-tool__chevron path")!.getBoundingClientRect();
          const body = document.querySelector<HTMLElement>(".cv-step.is-lead .cv-step-thought__body")!;
          return {
            expanded: button.getAttribute("aria-expanded"),
            text: label.textContent!.trim(),
            gap: glyph.left - words.right,
            float: getComputedStyle(button).float,
            above: glyph.bottom <= body.getBoundingClientRect().top + 0.5,
            first: glyph.bottom <= words.top + 22.5,
          };
        });
        expect(lead.expanded).toBe("true");
        expect(lead.text).toMatch(/^The fetch helper retries every failure the same way/);
        expect(lead.gap).toBeGreaterThanOrEqual(0);
        expect(lead.gap).toBeLessThanOrEqual(8);
        expect(lead.float).toBe("none");
        expect(lead.above).toBe(true);
        expect(lead.first).toBe(true);
      } finally {
        await page.close();
      }
    });

    test(`a working sub-session line has no spinner, a 12px mark and a shimmer (${theme.file})`, async () => {
      const page = await open("agent-pane.long-report", "lead-finished-working", theme.name);
      try {
        const line = await page.evaluate(() => {
          const row = document.querySelector<HTMLElement>(".cv-task-line")!;
          const mark = row.querySelector<HTMLElement>(".cv-tool__icon svg, .cv-tool__icon img")!;
          return {
            state: row.getAttribute("data-task-line"),
            live: row.classList.contains("is-live"),
            spinners: row.querySelectorAll(".cv-spinner").length,
            shimmer: row.querySelectorAll(".cv-row-shimmer").length,
            mark: mark.getBoundingClientRect().width,
          };
        });
        expect(line.state).toBe("working");
        expect(line.live).toBe(true);
        expect(line.spinners).toBe(0);
        expect(line.shimmer).toBe(1);
        expect(line.mark).toBe(12);
      } finally {
        await page.close();
      }
    });
  }
});
