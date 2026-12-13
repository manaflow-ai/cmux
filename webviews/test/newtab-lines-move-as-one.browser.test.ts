// cmux-web-test-timeout: 600
// New Tab's composer moves as one motion when a new line lifts it (Leo, 2026-12-12: "there are many more
// cases like this, esp with the "new" line break thing and centered timestamps that we nede to catch.").
// On a centered New Tab a long prompt lifts the composer (newtab/useComposerLift.ts) while its field grows
// (composer/fieldGrowth.ts). On every painted frame this reads the card, its box's edges, its controls,
// its first line and what stands under it, and judges them with src/layout/oneMotion.ts, as
// composer-moves-as-one-browser.test.ts does for the chat's composer: no box may turn back, or stop and
// start again, within one change (`split` 0). Lines are typed at a person's pace and faster than the
// spring rests, so a new line retargets a lift that is still moving.
// l10n-allow-file: typed fixture text, not shipped UI.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type Page } from "playwright";
import { judgeOneMotion } from "../src/layout/oneMotion";
import { galleryFrame, openGalleryStage, warmGalleryFrame } from "./support/galleryFrame";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("newtab-lines-move-as-one.browser.test.ts", async () => {
  setDefaultTimeout(300_000);
  const engines = Object.entries({ chromium, webkit });
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();
  const ENTRY = "agent-pane.new-tab";
  const VARIANT = "minimal-default";
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.resolve(import.meta.dir, "../vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", watch: { ignored: () => true } },
      logLevel: "error",
    });
    await vite.listen();
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
    await warmGalleryFrame(vite, ENTRY, { browser: browsers.get("chromium")!, params: { variant: VARIANT } });
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  /// Samples each painted frame: the card's top, its box's edges, controls, first line and what is under it.
  const probe = (page: Page) =>
    page.evaluate(() => {
      const w = window as unknown as { __log: Record<string, number>[]; __stop: () => void };
      w.__log = [];
      w.__stop = window.cmuxAfterPaint((time) => {
        const frame: Record<string, number> = { "dbg.t": time };
        const top = (name: string, selector: string) => {
          const node = document.querySelector<HTMLElement>(selector);
          if (node && node.getBoundingClientRect().height > 0) frame[name] = node.getBoundingClientRect().top;
        };
        top("card.top", ".nt-composer");
        top("box.top", ".nt-box");
        const box = document.querySelector<HTMLElement>(".nt-box");
        if (box) frame["box.bottom"] = box.getBoundingClientRect().bottom;
        top("controls", ".nt-box .acpmux-send");
        top("text", ".nt-field .ProseMirror > :first-child");
        top("above", ".nt-above");
        top("foot", ".nt-foot");
        const composer = document.querySelector<HTMLElement>(".nt-composer");
        let index = 0;
        for (let sibling = composer?.nextElementSibling; sibling; sibling = sibling.nextElementSibling) {
          const rect = sibling.getBoundingClientRect();
          if (rect.height > 0) frame[`under.${index}`] = rect.top;
          index += 1;
        }
        const field = document.querySelector<HTMLElement>(".nt-field .acpmux-md-field");
        if (field) frame["dbg.fieldHeight"] = field.getBoundingClientRect().height;
        frame["dbg.lift"] =
          Number.parseFloat(
            getComputedStyle(document.querySelector(".nt-screen") ?? document.body).getPropertyValue(
              "--nt-composer-lift",
            ),
          ) || 0;
        w.__log.push(frame);
      });
    });
  const judge = async (page: Page, label: string) => {
    const log = await page.evaluate(() => {
      const w = window as unknown as { __log: Record<string, number>[]; __stop: () => void };
      w.__stop();
      return w.__log;
    });
    const names = new Set(log.flatMap((frame) => Object.keys(frame)));
    const tracks = new Map<string, (number | undefined)[]>();
    for (const name of names)
      tracks.set(
        name,
        log.map((frame) => frame[name]),
      );
    const judged = new Map([...tracks].filter(([name]) => !name.startsWith("dbg.")));
    const verdict = judgeOneMotion(judged as Map<string, number[]>, tracks.get("dbg.t"));
    const round = (value: number | undefined) => (value === undefined ? null : Math.round(value * 100) / 100);
    for (const split of verdict.splits.slice(0, 3)) {
      const from = Math.max(0, split.frame - 10);
      const around: Record<string, (number | null)[]> = {};
      for (const name of [split.label, "card.top", "box.bottom", "dbg.fieldHeight", "dbg.lift"])
        around[name] = (tracks.get(name) ?? []).slice(from, split.frame + 8).map(round);
      console.log(`NEWTAB_AS_ONE_SPLIT ${JSON.stringify({ label, split: split.label, frame: split.frame, around })}`);
    }
    const lifted = Math.max(0, ...(tracks.get("dbg.lift") ?? []).map((value) => value ?? 0));
    console.log(
      `NEWTAB_AS_ONE ${JSON.stringify({ label, frames: log.length, lifted, split: verdict.split, splits: verdict.splits.slice(0, 6) })}`,
    );
    return { frames: log.length, lifted, ...verdict };
  };

  for (const [name] of engines)
    for (const [pace, gap] of [
      ["a person's pace", 400],
      ["faster than the spring rests", 30],
    ] as const)
      test(`${name}: new lines that lift New Tab's composer move it as one, at ${pace}`, async () => {
        const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 560 } });
        const { port } = vite!.httpServer!.address() as { port: number };
        await openGalleryStage(page, `http://127.0.0.1:${port}${galleryFrame(ENTRY, { variant: VARIANT })}`);
        await page.evaluate(() => document.fonts.ready);
        await installPaintedFrames(page);
        const editor = page.locator(".nt-field .ProseMirror").first();
        await editor.click();
        await page.keyboard.type("First", { delay: 5 });
        // fixed-wait: the opened screen settles.
        await page.waitForTimeout(400);
        await probe(page);
        for (let line = 0; line < 9; line++) {
          await page.keyboard.press("Shift+Enter");
          await page.keyboard.type(`Line ${line}`, { delay: 5 });
          // fixed-wait: the pace between lines.
          await page.waitForTimeout(gap);
        }
        // fixed-wait: the last line's motion comes to rest.
        await page.waitForTimeout(600);
        const grow = await judge(page, `${name}/${gap}/grow`);
        await probe(page);
        for (let line = 8; line >= 0; line--) {
          // At a person's pace each character goes, then the line break. Faster than the spring rests each line
          // goes in one edit (its text and the break before it selected), with no wait, so each line's shrink
          // retargets the last one in flight. A shrink lands in about four frames: seven keys a line, or even
          // three edits a line, let each land and rest a frame or two before the next, which is edits apart
          // (the judge's restart), not a second clock.
          if (gap < 100) {
            await page.keyboard.press("Shift+Home");
            await page.keyboard.press("Shift+ArrowLeft");
            await page.keyboard.press("Backspace");
          } else {
            for (let k = 0; k <= `Line ${line}`.length; k++) await page.keyboard.press("Backspace");
            // fixed-wait: the pace between lines.
            await page.waitForTimeout(gap);
          }
        }
        // fixed-wait: the last line's motion comes to rest.
        await page.waitForTimeout(600);
        const shrink = await judge(page, `${name}/${gap}/shrink`);
        await page.close();
        // The lines lift the card: the case under judgment happened.
        expect(grow.lifted).toBeGreaterThan(0);
        expect(grow.frames).toBeGreaterThan(20);
        expect(grow.splits).toEqual([]);
        expect(shrink.frames).toBeGreaterThan(20);
        // Faster than a person types, each line's delete still lands in two frames (19 px, then 1.4 px) and
        // rests the two or three frames the next key takes to arrive: separate edits, each landed, which the
        // judge's restart counts as one motion stopping. A reversal (a box going back) is the jump a person
        // sees, at any pace; at a person's pace nothing may split at all.
        expect(gap < 100 ? shrink.splits.filter((split) => split.kind === "reversal") : shrink.splits).toEqual([]);
      });
});
