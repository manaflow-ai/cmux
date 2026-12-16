// Tool-call carets trail their rows, while message carets follow their labels through hover, focus
// and nested expansion.
// Durations remain trailing and the message toggle still covers the blank part of its row.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { mkdir, writeFile } from "node:fs/promises";
import { chromium, type Browser } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { galleryStageServer, type GalleryStageServer } from "./support/galleryStageServer";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("agent-pane-transcript-chevron-column.test.ts", async () => {
  setDefaultTimeout(120_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("agent-pane-transcript-chevron-column: skipping (run `bunx playwright install chromium`)");
    return;
  }
  const webviews = path.resolve(import.meta.dir, "..");
  let server: GalleryStageServer;
  let browser: Browser;

  beforeAll(async () => {
    browser = await chromium.launch({ headless: true });
    server = await galleryStageServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      warm: async (vite) => {
        await warmGalleryFrame(vite, "agent-pane.transcript-chevron-column", {
          browser,
          params: { variant: "light", colorScheme: "light" },
        });
      },
    });
  });
  afterAll(async () => {
    await browser?.close();
    await server?.close();
  });

  for (const width of [760, 420]) {
    for (const variant of ["light", "dark"] as const)
      test(`aligns tool chevrons at the edge and message chevrons inline in ${variant} at ${width}px`, async () => {
        const page = await browser.newPage({
          viewport: { width, height: 640 },
          deviceScaleFactor: 2,
          reducedMotion: "reduce",
        });
        const url = new URL(
          galleryFrame("agent-pane.transcript-chevron-column", { variant, colorScheme: variant }),
          server.origin,
        );
        url.pathname = server.framePath;
        await page.goto(url.href);
        await page.locator("[data-chevron-column]").waitFor({ state: "attached" });
        const before = await page
          .locator("[data-chevron-column] .cv-tool__chevron")
          .evaluateAll((nodes) => nodes.map((node) => Math.round(node.getBoundingClientRect().right * 10) / 10));
        expect(before).toHaveLength(8);
        const command = page.locator('[data-label="command"] .cv-command');
        await command.hover();
        await command.focus();
        const after = await page
          .locator("[data-chevron-column] .cv-tool__chevron")
          .evaluateAll((nodes) => nodes.map((node) => Math.round(node.getBoundingClientRect().right * 10) / 10));
        expect(after).toEqual(before);
        const inlineGaps = await page
          .locator("[data-chevron-column] .chevron-column-gallery__row")
          .evaluateAll((rows) =>
            rows.map((row) => {
              const caretElement = row.querySelector<HTMLElement>(".cv-tool__chevron")!;
              const caret = caretElement.getBoundingClientRect();
              const label = row
                .querySelector<HTMLElement>(
                  ".cv-tool__text, .cv-command__text, .cv-thought__label, .cv-agentmsg__preview",
                )!
                .getBoundingClientRect();
              return {
                gap: caret.left - label.right,
                token: Number.parseFloat(getComputedStyle(row).getPropertyValue("--cv-disclosure-gap")),
                tool: (() => {
                  const tools = row.querySelector<HTMLElement>(":scope > .cv-tools");
                  const tool = caretElement.parentElement;
                  const container = tool?.parentElement;
                  return (
                    tools !== null &&
                    container != null &&
                    (container === tools || container.parentElement === tools) &&
                    tool?.matches(".cv-tool[data-tool-id]") === true
                  );
                })(),
                edge: row.getBoundingClientRect().right - caret.right,
              };
            }),
          );
        const messageGaps = inlineGaps.filter(({ tool }) => !tool);
        expect(messageGaps.every(({ gap, token }) => Number.isFinite(token) && gap >= -0.5 && gap <= token + 0.5)).toBe(
          true,
        );
        const toolEdges = inlineGaps.filter(({ tool }) => tool).map(({ edge }) => edge);
        expect(toolEdges).toHaveLength(3);
        expect(toolEdges.filter((edge) => edge < -0.5 || edge > 1.5)).toEqual([]);
        const action = await command.evaluate((row) => {
          const meta = row.querySelector(".cv-command__meta")!.getBoundingClientRect();
          const chevron = row.querySelector(".cv-tool__chevron")!.getBoundingClientRect();
          return { meta: meta.toJSON(), chevron: chevron.toJSON() };
        });
        expect(action.meta.right).toBeLessThanOrEqual(action.chevron.left + 0.5);
        if (process.env.CMUX_CHEVRON_ARTIFACT_DIR) {
          await mkdir(process.env.CMUX_CHEVRON_ARTIFACT_DIR, { recursive: true });
          await page.locator("[data-chevron-column]").screenshot({
            path: path.join(process.env.CMUX_CHEVRON_ARTIFACT_DIR, `collapsed-${variant}-${width}.png`),
          });
        }
        if (width === 760) {
          const toggle = page.locator(".cv-agentmsg__toggle");
          const size = await toggle.boundingBox();
          await toggle.click({ position: { x: size!.width - 2, y: size!.height / 2 } });
          expect(await toggle.getAttribute("aria-expanded")).toBe("true");
          await page.locator(".cv-agentmsg__chevron").click();
          expect(await toggle.getAttribute("aria-expanded")).toBe("false");
        }
        const preview = page.locator('[data-label="preview"]');
        const thumbnail = preview.locator(".cv-tool-visual");
        const disclosure = preview.locator("button.cv-tool");
        const edge = () =>
          preview.evaluate(async (row) => {
            const caret = row.querySelector(".cv-tool__chevron")!;
            // A square SVG has a wider bounding box partway through its quarter turn.
            const turns = caret
              .getAnimations()
              .filter(
                (animation) => animation instanceof CSSTransition && animation.transitionProperty === "transform",
              );
            await Promise.allSettled(turns.map((animation) => animation.finished));
            return Math.abs(row.getBoundingClientRect().right - caret.getBoundingClientRect().right);
          });
        await thumbnail.hover();
        const gap = await preview.evaluate((row) => {
          const image = row.querySelector(".cv-tool-visual")!.getBoundingClientRect();
          const meta = row.querySelector(".cv-command__meta")!.getBoundingClientRect();
          const caret = row.querySelector(".cv-tool__chevron")!.getBoundingClientRect();
          return { before: image.left - meta.right, after: caret.left - image.right };
        });
        expect(gap.before).toBeGreaterThanOrEqual(0);
        expect(gap.after).toBeGreaterThanOrEqual(0);
        expect(await edge()).toBeLessThanOrEqual(1.5);
        await disclosure.click();
        expect(await disclosure.getAttribute("aria-expanded")).toBe("true");
        expect(await thumbnail.count()).toBe(0);
        expect(await edge()).toBeLessThanOrEqual(1.5);
        await disclosure.click();
        await thumbnail.waitFor();
        await command.click();
        const copy = page.locator('[data-label="command"] .cv-shell__actions button[aria-label="Copy"]');
        await copy.waitFor();
        await copy.hover();
        await copy.focus();
        await page.locator('[data-label="group"] > .cv-tools > button').click();
        await page.locator('[data-label="run"] > .cv-tools > button').click();
        await page.locator('[data-label="thought"] .cv-thought').click();
        const expanded = await page
          .locator("[data-chevron-column] .cv-tool__chevron")
          .evaluateAll((nodes) => nodes.map((node) => Math.round(node.getBoundingClientRect().right * 10) / 10));
        const stepGaps = await page.locator(".cv-steps .cv-tool").evaluateAll((rows) =>
          rows.map((row) => {
            const caret = row.querySelector(".cv-tool__chevron")!.getBoundingClientRect();
            const label = row.querySelector(".cv-command__text, .cv-tool__text")!.getBoundingClientRect();
            return {
              gap: caret.left - label.right,
              token: Number.parseFloat(getComputedStyle(row).getPropertyValue("--cv-disclosure-gap")),
            };
          }),
        );
        expect(stepGaps).toHaveLength(2);
        expect(stepGaps.every(({ gap, token }) => gap >= -0.5 && gap <= token + 0.5)).toBe(true);
        expect(expanded).toHaveLength(12);
        expect(expanded.length).toBeGreaterThan(before.length);
        expect(await page.locator("[data-chevron-column] .acpmux-row__copy").count()).toBe(0);
        if (process.env.CMUX_CHEVRON_ARTIFACT_DIR) {
          const directory = process.env.CMUX_CHEVRON_ARTIFACT_DIR;
          await mkdir(directory, { recursive: true });
          await writeFile(
            path.join(directory, `rects-${variant}-${width}.json`),
            JSON.stringify({ width, before, after, expanded, action }, null, 2),
          );
          await page.screenshot({
            path: path.join(directory, `chevrons-${variant}-${width}.png`),
            fullPage: true,
          });
        }
        await page.close();
      });
  }
});
