// cmux-web-test-timeout: 300
// The quiet row under the composer keeps one fit step for one width: the model chip never sticks on
// its short words ("Opus Med") with room to spare, never draws words meant for screen readers, and
// so never flips between "Opus 5.5 Medium" and "Opus Med" (Leo, 2026-11-28: "we just have insanely
// wack looking loading states. it's slow + it has [bad] situations that happen").
//
// The pane does not load ui.css, so `.ui-sr-only` (the status dot's live words, "Codex didn't
// start") drew as visible, wrapping text in the row. As a row item it also took whatever room the
// chips freed when they stepped down, so the row's summed width never shrank and `rowStep` from a
// lower step never climbed back. The real pane (`?mock`) at widths across the fit boundaries forces
// each step and asks `rowStep` for the step that fits: from every start, the answer agrees, apart from
// the LABELS_BACK band (going back needs 4 px of clear room).
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("agent-pane-quiet-row-fit-steady.test.ts", async () => {
  setDefaultTimeout(280_000);
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/?mock");
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  // Reduce Motion too: its 0.01ms clamp (shared/desktop.css) held a form's visibility for a frame, so
  // both forms drew at once and the fit read the row wrong and flipped.
  for (const reducedMotion of ["no-preference", "reduce"] as const)
    test(`the quiet row's fit step is the same from every starting step, and its live words stay unseen (motion: ${reducedMotion})`, async () => {
      const page = await browser!.newPage({ viewport: { width: 470, height: 700 }, reducedMotion });
      const loops: string[] = [];
      page.on("console", (message) => {
        if (message.text().includes("ResizeObserver loop")) loops.push(message.text());
      });
      page.on("pageerror", (error) => {
        if (error.message.includes("ResizeObserver loop")) loops.push(error.message);
      });
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/?mock`);
      await page.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, { timeout: 60_000 });
      await page.evaluate(() =>
        (window as unknown as { cmuxAcpmuxComposer?: (o: object) => void }).cmuxAcpmuxComposer?.({ plainFooter: true }),
      );
      await page.waitForSelector('.acpmux-composer-foot[data-footer-look="plain"]', { timeout: 30_000 });
      await page.evaluate(() => document.fonts.ready);

      // Screen-reader words in the row take no room and draw nothing.
      const live = await page.evaluate(() =>
        [...document.querySelectorAll<HTMLElement>(".acpmux-composer-foot .ui-sr-only")].map((el) => {
          const s = getComputedStyle(el);
          return { position: s.position, width: el.getBoundingClientRect().width };
        }),
      );
      expect(live.length).toBeGreaterThan(0);
      for (const one of live) {
        expect(one.position).toBe("absolute");
        expect(one.width).toBeLessThanOrEqual(1);
      }

      const rows: { room: number; from: number[] }[] = [];
      for (let width = 470; width >= 330; width -= 1) {
        await page.setViewportSize({ width, height: 700 });
        rows.push(
          await page.evaluate(async () => {
            const url = "/composerRowFit.ts";
            const fit = await import(/* @vite-ignore */ url);
            const bar = document.querySelector<HTMLElement>(".acpmux-composer-foot")!;
            const units = ["access", "effort", "mic", "model"];
            const force = (step: number) => {
              const forms = fit.fitForms(Number.POSITIVE_INFINITY, step);
              if (step) bar.dataset.fitExtra = String(step);
              else delete bar.dataset.fitExtra;
              for (const unit of units)
                if (forms[unit] === "full") bar.removeAttribute(`data-fit-${unit}`);
                else bar.setAttribute(`data-fit-${unit}`, forms[unit]);
            };
            const was = Number(bar.dataset.fitExtra ?? 0);
            const from: number[] = [];
            for (let step = 0; step <= 4; step++) {
              force(step);
              from.push(fit.rowStep(bar));
            }
            force(was);
            return { room: bar.clientWidth, from };
          }),
        );
      }
      // From step 0 there is no band: that answer is the step that fits. Another start may answer
      // differently only while the room is inside the 4 px band, i.e. the fitting step 5 px narrower is
      // its answer.
      const fits = (room: number) => rows.find((row) => row.room === room)?.from[0];
      const disagree: string[] = [];
      for (const row of rows)
        row.from.forEach((step, start) => {
          if (step === row.from[0]) return;
          const inBand = [1, 2, 3, 4, 5].some((less) => fits(row.room - less) === step);
          if (!inBand) disagree.push(`${row.room}px: from ${start} -> ${step}, fits ${row.from[0]}`);
        });
      expect(rows.some((row) => row.from[0] > 0)).toBe(true);
      expect(disagree).toEqual([]);
      // The fit settles: its own form changes never start another round.
      expect(loops).toEqual([]);
      await page.close();
    });
});
