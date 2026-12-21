// The model button names the model and opens the model menu; effort is its own chip right after it,
// the level alone with no chevron (Aziz, 2026-12-15: match the iPhone composer's model and effort
// pickers). Leo 2026-10-20 had one "Opus 5.5  Medium" button, its levels in its menu; before that
// (P0 #8) Reasoning was its own chip too. The model menu keeps the levels where a model and its effort
// are picked together (the running model's side dropdown, #27948), and has no Effort row of its own.
// Effort must stay reachable and live before the session reports its options (P0 #8's point): the
// chip lists real levels with one checked, never a picture.
//
// At the boundary a person meets, in real Chromium: a pointer press at each chip's centre (so
// whatever is on top takes it) at 760, 400 and 300 px, on the New Tab page, a new chat and a live
// chat. No chip says "Reasoning", and the model chip names no level.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { COMPACT_MODEL_MENU } from "./support/compactModelMenu";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("reasoning-own-control.test.ts", async () => {
  setDefaultTimeout(180_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("reasoning-own-control: skipping (run `bunx playwright install chromium`)");
    describe.skip("reasoning own control", () => test("chromium", () => {}));
    return;
  }

  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  const url = (entry: string, variant: string, width: number) =>
    `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}${galleryFrame(entry, { variant, frame: "component", width })}`;

  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(vite, "agent-pane.composer", { browser, params: { variant: "new-chat-reasoning" } });
    await warmGalleryFrame(vite, ["agent-pane.new-tab", "agent-pane.composer-row"], { browser });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const open = async (entry: string, variant: string, width: number): Promise<Page> => {
    const page = await browser!.newPage({ viewport: { width: width + 40, height: 640 } });
    await page.goto(url(entry, variant, width));
    await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1", undefined, {
      timeout: 120_000,
    });
    // `:visible`: New Tab keeps the pane's dock composer, its own model chip, beside the card's.
    await page.locator(".acpmux-chips .acpmux-model .acpmux-picker-button:visible").first().waitFor();
    await page.evaluate(() => document.fonts.ready);
    return page;
  };

  /** Presses the pointer at the centre of `selector`'s box: whatever is on top there takes it. */
  const pressCentre = async (page: Page, selector: string) => {
    const box = await page.locator(selector).first().boundingBox();
    if (!box) throw new Error(`${selector} has no box`);
    await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
  };

  // `inline`: the caller picks model and effort together (New Tab and a live chat), so the running
  // model's effort is also a side dropdown beside its row in the model menu (#27948).
  // `root`: the composer whose row is read; the New Tab stage also lays out the pane's dock composer.
  const cases: [string, string, string, boolean, string][] = [
    ["New Tab", "agent-pane.new-tab", "reasoning-chip", true, ".nt-foot"],
    ["new chat", "agent-pane.composer", "new-chat-reasoning", false, "body"],
    ["live chat", "agent-pane.composer-row", "claude-auto", true, "body"],
  ];
  for (const [where, entry, variant, inline, root] of cases)
    for (const width of [760, 400, 300]) {
      // `:visible`: New Tab keeps a premounted chat view laid out of the page (an <Activity mode="hidden">).
      const MODEL_CHIP = `${root} .acpmux-chips .acpmux-model .acpmux-picker-button:visible`;
      const EFFORT_CHIP = `${root} .acpmux-chips .acpmux-effort .acpmux-picker-button:visible`;
      test(`${where} at ${width} px: the model chip names the model; effort is its own chip after it`, async () => {
        const page = await open(entry, variant, width);
        expect(await page.locator(".acpmux-fast").count()).toBe(0);
        expect(await page.locator(root).getByRole("button", { name: "Model", exact: true }).count()).toBe(1);
        expect(await page.locator(`${MODEL_CHIP} .acpmux-model-detail`).count()).toBe(0);
        const face = await page.locator(MODEL_CHIP).innerText();
        expect(face).not.toContain("Reasoning");
        // One effort chip, right after the model's, naming a level and drawing no chevron.
        expect(await page.locator(EFFORT_CHIP).count()).toBe(1);
        const next = await page
          .locator(`${root} .acpmux-chips .acpmux-model:visible`)
          .evaluate((model) => model.nextElementSibling?.classList.contains("acpmux-effort") ?? false);
        expect(next).toBe(true);
        // The level as drawn: its full name, or its short form ("Med"), a label drawn from `data-label`.
        const level = await page.locator(EFFORT_CHIP).evaluate((chip) =>
          [...chip.querySelectorAll<HTMLElement>("span")]
            .filter((span) => span.getClientRects().length > 0 && getComputedStyle(span).visibility === "visible")
            .map((span) => (span.dataset.label ?? span.textContent ?? "").trim())
            .join(" ")
            .trim(),
        );
        expect(level.length).toBeGreaterThan(0);
        expect(level).not.toContain("Reasoning");
        // No chevron on either chip (ChevronIcon's path).
        expect(
          await page.locator(`${EFFORT_CHIP} path[d^="M4.6 6.3"], ${MODEL_CHIP} path[d^="M4.6 6.3"]`).count(),
        ).toBe(0);
        await page.close();
      });

      test(`${where} at ${width} px: the effort chip opens live levels; the model menu repeats no Effort row`, async () => {
        const page = await open(entry, variant, width);
        await pressCentre(page, MODEL_CHIP);
        await page.locator(COMPACT_MODEL_MENU).first().waitFor();
        // The compact menu, not the full picker: that one is More models.
        expect(await page.locator(".acpmux-mp").count()).toBe(0);
        if (!(await page.locator(".acpmux-cols").count())) {
          expect(await page.getByRole("menuitem", { name: /^Effort/ }).count()).toBe(0);
          const side = page.locator(".acpmux-quick-model-effort[data-running] .acpmux-quick-effort-trigger");
          expect(
            await side.count(),
            `${where}: the side dropdown is offered exactly where model and effort are picked together`,
          ).toBe(inline ? 1 : 0);
        }
        await page.keyboard.press("Escape");
        await page.locator(COMPACT_MODEL_MENU).first().waitFor({ state: "detached" });
        await pressCentre(page, EFFORT_CHIP);
        const menu = page.locator(".acpmux-effort-menu").first();
        await menu.waitFor();
        expect(await menu.locator('[role="menuitemradio"]').count()).toBeGreaterThan(1);
        expect(await menu.locator('[role="menuitemradio"][aria-checked="true"]').count()).toBe(1);
        await page.keyboard.press("Escape");
        await page.close();
      });
    }
});
