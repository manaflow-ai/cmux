// The rows the page lays out for the App (metalRows/face.ts), drawn from what the App is sent in the place of the page's own: at rest,
// with the pointer on each part, in another theme and in another width, in a real browser (browser/metal-ink.harness.tsx). A
// received message is one: an agent's mark, a name that opens their chat, their first words and a chevron.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type Page } from "playwright";
import type { InkSaid, MetalInkPage } from "./browser/metal-ink.harness";
import { clearFaces, differing, drawFaces, facesIn, type Placed } from "./support/metalFaces";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("metal-face.browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  const SAID: InkSaid[] = ["Heard.", { message: `The shed is tidy. ${"The rakes hang by the door. ".repeat(12)}` }];
  const NOWHERE = { x: 880, y: 1_180 };
  /** Edges of letters and curves are not drawn alike by a second layer: this many pixels may be off. */
  const EDGES = 12;

  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/test/browser/metal-ink.html");
  });
  afterAll(async () => {
    await vite?.close();
  });

  const inPage = <Out>(page: Page, run: (ink: MetalInkPage) => Out | Promise<Out>) =>
    page.evaluate(`(${run.toString()})(window.__metalInk)`) as Promise<Out>;

  /** What the App was sent, for `facesIn` and `drawFaces` to read. */
  const take = (page: Page) =>
    page.evaluate(() => {
      const ink = (window as unknown as { __metalInk: MetalInkPage }).__metalInk;
      Object.assign(window, { __app: { rows: ink.rows(), paints: ink.paints() } });
    });

  async function open(browser: Browser): Promise<Page> {
    const page = await browser.newPage({ viewport: { width: 900, height: 1_400 } });
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}/test/browser/metal-ink.html`);
    await page.waitForFunction(() => "__metalInk" in window);
    await page.evaluate((said) => (window as any).__metalInk.show([], ...said), SAID);
    await page.waitForFunction(() => (window as any).__metalInk.rows().some(({ face }: { face?: unknown }) => face));
    await page.mouse.move(NOWHERE.x, NOWHERE.y);
    return page;
  }

  async function message(page: Page): Promise<Placed> {
    await take(page);
    const face = (await page.evaluate(facesIn)).find(({ kind }) => kind !== "acpmux-prompt");
    expect(face, "the message has a face").toBeDefined();
    return face!;
  }

  /** A place in `spot` that no spot over it covers; none when the parts in it leave it nothing of its own. */
  function free({ face: { spots = [] } }: Placed, spot: number): readonly [number, number] | undefined {
    const over = spots.slice(spot + 1).flatMap(({ r }) => r);
    const parts = Array.from({ length: 41 }, (_, at) => (at % 2 ? 41 - at : at) / 40).map((part) => 0.01 + part * 0.98);
    return spots[spot]!.r.flatMap(([left, top, width, height]) =>
      [0.5, 0.1, 0.9].flatMap((down) => parts.map((part) => [left + width * part, top + height * down] as const)),
    ).find(([px, py]) => !over.some(([a, b, c, d]) => px >= a && px <= a + c && py >= b && py <= b + d));
  }

  /** How many pixels of the page's own row are not those of the App's drawing of `face`, its pointer on `spot` at `place`. */
  async function off(page: Page, face: Placed, spot?: number, place?: readonly [number, number]): Promise<number> {
    const [x, y, w, h] = face.box;
    const clip = { x: x - 2, y, width: w + 4, height: h };
    if (place) {
      await page.mouse.move(x + place[0], y + place[1]);
      // The page's own colours take a moment to change.
      await page.evaluate(async () => {
        await new Promise((next) => requestAnimationFrame(next));
        await Promise.all(document.getAnimations().map((one) => one.finished.catch(() => undefined)));
      });
    }
    const own = await page.screenshot({ clip });
    await page.mouse.move(NOWHERE.x, NOWHERE.y);
    await page.evaluate(drawFaces, { faces: [face], on: spot });
    const drawn = await page.screenshot({ clip });
    await page.evaluate(clearFaces);
    return (await differing(page, own, drawn, [face.box], [clip.x, clip.y]))[0]!;
  }

  for (const [name, engine] of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as const) {
    if (!(await probeEngineOrSkip(`metal-face.browser.test.ts (${name})`, name, engine))) continue;
    let browser: Browser;
    beforeAll(async () => {
      browser = await engine.launch({ headless: true });
    });
    afterAll(async () => {
      await browser?.close();
    });

    test(`${name}: a message's line is drawn as the page draws it, at rest and with the pointer on each part`, async () => {
      const page = await open(browser);
      const face = await message(page);
      const { at, spots = [] } = face.face;
      const words = at.flatMap(({ t }) => (t === undefined ? [] : [t]));
      expect(words).toContain("shed-lane");
      expect(at.find(({ t }) => t?.startsWith("The shed is tidy."))?.cut).toBe("…");
      expect(spots.some(({ press, card }) => press !== undefined && card)).toBe(true);
      expect(await off(page, face), "at rest").toBeLessThan(EDGES);
      let tried = 0;
      for (const spot of spots.keys()) {
        const place = free(face, spot);
        if (!place) continue;
        tried += 1;
        expect(await off(page, face, spot, place), `on ${JSON.stringify(spots[spot])}`).toBeLessThan(EDGES);
      }
      expect(tried).toBeGreaterThan(1);
      await page.close();
    });

    test(`${name}: another theme sends colours alone, and another width the row again`, async () => {
      const page = await open(browser);
      const before = await message(page);
      const [paints, posts] = await inPage(page, (ink) => [ink.paints(), ink.posts()] as const);
      await page.emulateMedia({ colorScheme: "dark" });
      await page.evaluate(() => void (document.documentElement.dataset.theme = "dark"));
      await page.waitForFunction((was) => (window as any).__metalInk.posts().paints > was, posts.paints);
      const [dark, after] = await inPage(page, (ink) => [ink.paints(), ink.posts()] as const);
      expect(after.rows).toBe(posts.rows);
      expect(dark).toHaveLength(paints.length);
      expect(dark).not.toEqual(paints);
      const same = await message(page);
      expect(same.face).toEqual(before.face);
      expect(await off(page, same), "in the dark").toBeLessThan(EDGES);

      await page.setViewportSize({ width: 620, height: 1_400 });
      await page.waitForFunction(
        (was) =>
          (window as any).__metalInk.rows().some(({ face }: { face?: { w: number } }) => face && face.w < was - 100),
        before.face.w,
      );
      const narrow = await message(page);
      expect(narrow.face.at.map(({ t }) => t)).toEqual(before.face.at.map(({ t }) => t));
      expect(await off(page, narrow), "narrow").toBeLessThan(EDGES);
      await page.close();
    });

    test(`${name}: the card of a part the App's pointer is on is the one the page's own has`, async () => {
      const page = await open(browser);
      const { id, box, face } = await message(page);
      const spot = face.spots!.findIndex(({ card }) => card);
      const [x, y, w, h] = face.spots![spot]!.r[0]!;
      const from = [box[0] + x, box[1] + y, w, h] as const;
      const middle = { x: from[0] + w / 2, y: from[1] + h / 2 };
      await page.mouse.move(middle.x, middle.y);
      const own = await inPage(page, (ink) => ink.card());
      expect(own.words).toContain("shed-lane");
      await page.mouse.move(NOWHERE.x, NOWHERE.y);
      await inPage(page, (ink) => ink.noCard());
      await inPage(page, (ink) => ink.solo(true));
      const on = { id, key: "the name", press: `spot:${spot}`, from, foot: from[1] + h };
      await page.evaluate((hover) => (window as any).__metalInk.tell({ hover }), { ...middle, on });
      const card = await inPage(page, (ink) => ink.card());
      expect(card.words).toBe(own.words);
      for (const [side, at] of card.box.entries())
        expect(Math.abs(at - own.box[side]!), `${card.box.join()} for ${own.box.join()}`).toBeLessThan(0.5);
      await page.evaluate((hover) => (window as any).__metalInk.tell({ hover }), NOWHERE);
      await inPage(page, (ink) => ink.noCard());
      await page.close();
    });
  }
});
