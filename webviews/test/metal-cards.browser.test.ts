// The cards only the page can draw stand over the app's Metal transcript in the room it keeps for each (metalRows/AppCards.tsx):
// there they look as the page's own transcript has them, tell how tall they are, stand still while a wheel over them, or over the
// frame in one, moves the app's transcript, and take the keyboard only where they show. In a real browser
// (browser/metal-ink.harness.tsx), at an address where a document has its frame.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type Page } from "playwright";
import type { MetalInkPage } from "./browser/metal-ink.harness";
import type { EditingAt } from "../src/agent-session/acpmux/metalRows/asked";
import type { MetalBlock } from "../src/agent-session/acpmux/metalRows/md/schema";
import { apart } from "./support/apart";
import { devHighlightWorker } from "./support/devHighlightWorker";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("metal-cards.browser.test.ts", async () => {
  // gallery-frame-every-entry: it is a page of its own that is named as the gallery's, for a document to have its frame there.
  const HARNESS = "/test/browser/metal-cards/frame.html";
  const fence = (lang: string, code: string) => ["```" + lang, code, "```"].join("\n");
  const BED =
    '<h1>Fern bed</h1>\n<p>Water it in the morning.</p>\n<div style="height:120px;background:#2a7">Moss</div>';
  const LEAF = [
    '<svg xmlns="http://www.w3.org/2000/svg" width="240" height="140">',
    '  <circle cx="70" cy="70" r="50" fill="#2a7"/>',
    '  <rect x="140" y="30" width="80" height="80" fill="#c63"/>',
    "</svg>",
  ].join("\n");
  const POND = "<!doctype html><title>Pond</title><h2>Pond</h2><p>Four fish, one frog.</p>";
  const TOUR = JSON.stringify({
    summary: "A small garden with four beds.",
    modules: [{ path: "beds/", about: "What grows" }],
    run: [{ command: "rake paths", about: "Clears the paths" }],
    tasks: [{ title: "Rake the paths", prompt: "Rake the paths between the beds." }],
  });
  /// A tour is last: it has a button at its end.
  const CARDS = [
    fence("html", BED),
    fence("svg", LEAF),
    fence("cmux-render", POND),
    "https://example.com/pond.mp4",
    fence("cmux-tour", TOUR),
  ];
  const REPLY = CARDS.map((card, at) => `Bed ${at}:\n\n${card}`).join("\n\n") + "\n\nThat is all.";
  const OWN = ".acpmux-scroll :is(.acpmux-render-card, .acpmux-tour, p:has(> .cv-media))";
  const LAID = ".metal-card__own > *";

  setDefaultTimeout(120_000);
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
      plugins: [devHighlightWorker()],
    });
    await vite.listen();
    await warmViteServer(vite, HARNESS);
  });
  afterAll(() => vite?.close());

  async function open(browser: Browser): Promise<Page> {
    // At a scale of 1: Chromium's screenshots draw a sandboxed frame at that size, whatever the page's is.
    const page = await browser.newPage({ viewport: { width: 900, height: 1_800 }, deviceScaleFactor: 1 });
    // How tall each frame said its document is, last.
    await page.addInitScript(() => {
      const told = ((window as any).told = new Map<unknown, number>());
      addEventListener("message", ({ source, data }) => {
        if (typeof data?.height === "number") told.set(source, data.height);
      });
    });
    const { port } = vite!.httpServer!.address() as { port: number };
    // The server may gather its packages anew while a page loads, whose addresses for them fail then.
    const failed: string[] = [];
    page.on("pageerror", ({ message }) => failed.push(message));
    page.on("response", (answer) => void (answer.status() >= 500 && failed.push(`${answer.status()} ${answer.url()}`)));
    for (let load = 0; load < 3; load += 1) {
      await page.goto(`http://127.0.0.1:${port}${HARNESS}?entry=cards`);
      if (await page.evaluate(() => "__metalInk" in window)) return page;
      console.log("the harness did not load:", failed);
    }
    throw new Error(`the harness did not load: ${failed.join("; ")}`);
  }
  const inPage = <Out>(page: Page, run: (ink: MetalInkPage) => Out | Promise<Out>) =>
    page.evaluate(`(${run.toString()})(window.__metalInk)`) as Promise<Out>;
  type Drawn = { id: string; h: number };
  const stand = (page: Page, at: EditingAt[]): Promise<Drawn[]> =>
    page.evaluate((at) => (window as any).__metalInk.stand(at), at);
  type Card = Extract<MetalBlock, { b: "c" }>;
  const cards = async (page: Page): Promise<Card[]> =>
    (await inPage(page, (ink) => ink.rows())).flatMap(({ md = [] }) =>
      md.filter((block): block is Card => block.b === "c" && block.live !== undefined),
    );
  type Box = { x: number; y: number; w: number; h: number };
  /// Where the cards `on` are, once each frame in them is as tall as its document and none has moved for a while.
  const boxes = (page: Page, on: string): Promise<Box[]> =>
    page.evaluate(async (on) => {
      const read = () =>
        [...document.querySelectorAll(on)].map((card) => {
          const { x, y, width: w, height: h } = card.getBoundingClientRect();
          return { x, y, w, h };
        });
      let last = "";
      for (let still = 0, turn = 0; still < 40; turn += 1) {
        await new Promise(requestAnimationFrame);
        const now = JSON.stringify(read());
        // The first a frame says may be of a document with nothing in it yet: none here is less than 60px tall.
        const frames = [...document.querySelectorAll(on)]
          .flatMap((card) => [...card.querySelectorAll("iframe")])
          .map((frame) => [frame.clientHeight, (window as any).told.get(frame.contentWindow) ?? 0]);
        const whole = frames.every(([h, said]) => said >= 60 && Math.abs(h! - said) < 2);
        still = whole && now === last ? still + 1 : 0;
        last = now;
        if (turn > 1_200) throw new Error(`no rest: ${now}, frames ${JSON.stringify(frames)}`);
      }
      return read();
    }, on);
  /// The rooms of the reply's cards, where the page's own transcript has them; then the app's alone, and the page's cards in them.
  const lay = async (page: Page, reply = REPLY) => {
    await page.evaluate((reply) => (window as any).__metalInk.show([], reply), reply);
    const own = await boxes(page, OWN);
    const at = (await cards(page)).map(({ live }, n) => ({ id: live!.id, x: own[n]!.x, y: own[n]!.y, w: own[n]!.w }));
    return { own, at };
  };
  const shot = async (page: Page, { x, y, w, h }: Box, file: string) => {
    const taken = await page.screenshot({ clip: { x, y, width: w, height: h } });
    const { CMUX_HOVER_CAPTURE_DIR: kept } = process.env;
    if (kept) await Bun.write(path.join(kept, file), taken);
    return taken.toString("base64");
  };
  const middle = ({ x, y, w, h }: Box): [number, number] => [x + w / 2, y + h / 2];
  const movedTo = (page: Page, to: number) =>
    page
      .waitForFunction((to) => (window as any).__metalInk.moved() === to, to, { timeout: 10_000 })
      .catch(async () => {
        throw new Error(`moved ${await inPage(page, (ink) => ink.moved())}, not ${to}`);
      });

  for (const [name, engine] of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as const) {
    if (!(await probeEngineOrSkip(`metal-cards.browser.test.ts (${name})`, name, engine))) continue;

    test(`${name}: a card in its room is the one of the page's own transcript, which has no frame then`, async () => {
      const browser = await engine.launch({ headless: true });
      const page = await open(browser);
      const { own, at } = await lay(page);
      console.log(
        name,
        "heights, guessed and drawn",
        (await cards(page)).map(({ live }, n) => [live!.h, own[n]!.h]),
      );
      expect((await cards(page)).map(({ as, label }) => [as, label])).toEqual([
        ["preview", "HTML"],
        ["preview", "SVG"],
        ["render", "Pond"],
        ["video", undefined],
        ["tour", "cmux-tour"],
      ]);
      const before = await Promise.all(own.map((box, n) => shot(page, box, `card-${name}-${n}-page.png`)));

      await inPage(page, (ink) => ink.solo(true));
      const drawn = await stand(page, at);
      const laid = await boxes(page, LAID);
      expect(laid).toEqual(own);
      expect(drawn.map(({ h }) => Math.round(h))).toEqual(own.map(({ h }) => Math.round(h)));
      // Its row says so too.
      const said = (await cards(page)).map(({ live }) => live!);
      expect(said.map(({ id }) => id)).toEqual(at.map(({ id }) => id));
      expect(said.map(({ h }) => Math.round(h))).toEqual(own.map(({ h }) => Math.round(h)));
      expect(await page.locator(".acpmux-scroll iframe").count()).toBe(0);
      expect(await page.locator(".metal-cards iframe").count()).toBe(3);
      for (const [n, box] of laid.entries()) {
        const off = await apart(page, [before[n]!, await shot(page, box, `card-${name}-${n}-app.png`)], {
          radius: 1,
          solid: 40,
        });
        console.log(name, n, off);
        expect(off).toBeLessThan(0.01);
      }

      await inPage(page, (ink) => ink.solo(false));
      expect(await boxes(page, OWN)).toEqual(own);
      expect(await page.locator(".metal-cards").count()).toBe(0);
      await browser.close();
    });

    test(`${name}: a wheel over a card, or over its frame, moves the app's transcript and no card`, async () => {
      const browser = await engine.launch({ headless: true });
      const page = await open(browser);
      const { own, at } = await lay(page);
      await inPage(page, (ink) => ink.solo(true));
      await stand(page, at);
      const laid = await boxes(page, LAID);
      let to = 0;
      for (const [over, by] of [
        [4, 40],
        [1, 60],
        [1, -90],
      ] as const) {
        await page.mouse.move(...middle(own[over]!));
        for (let turn = 0; turn < 5; turn += 1) await page.mouse.wheel(0, by);
        await movedTo(page, (to += 5 * by));
        expect(await boxes(page, LAID)).toEqual(laid);
        // The app's transcript came to rest, here where it was.
        await stand(page, at);
      }
      // Beside the cards the pointer is the app's.
      const beside = await page.evaluate(
        ([x, y]) => document.elementFromPoint(x!, y!)?.closest(".metal-cards") ?? null,
        [own[0]!.x - 8, own[0]!.y + 8],
      );
      expect(beside).toBeNull();
      await browser.close();
    });

    test(`${name}: a card keeps its frame and its state as it stands elsewhere, and tells of another look`, async () => {
      const browser = await engine.launch({ headless: true });
      const page = await open(browser);
      const { own, at } = await lay(page);
      await inPage(page, (ink) => ink.solo(true));
      await stand(page, at);
      await boxes(page, LAID);
      let loads = 0;
      page.on("framenavigated", () => (loads += 1));
      const up = at.map((one) => ({ ...one, y: one.y - 40 }));
      await stand(page, up);
      expect(await boxes(page, LAID)).toEqual(own.map((box) => ({ ...box, y: box.y - 40 })));
      expect(loads).toBe(0);

      // Its source takes other room than the document.
      const [first] = await cards(page);
      await page.locator(`${LAID} .cv-codeblock__actions button`).first().click();
      await page.waitForFunction(
        ([id, h]) =>
          (window as any).__metalInk.painted().some(([one, now]: [string, number]) => one === id && now !== h),
        [first!.live!.id, first!.live!.h] as const,
      );
      const source = await boxes(page, LAID);
      const [now] = await cards(page);
      expect(now!.live!.id).toBe(first!.live!.id);
      expect(now!.live!.h).toBeCloseTo(source[0]!.h, 1);
      expect(source.slice(1)).toEqual(own.slice(1).map((box) => ({ ...box, y: box.y - 40 })));

      // One that is out of the transcript's view takes no keyboard, and one far away is taken down.
      const bottom = await page.evaluate(
        () => document.querySelector(".acpmux-scroll")!.getBoundingClientRect().bottom,
      );
      await stand(page, [up[2]!, { ...up[4]!, y: bottom + 40 }]);
      expect(
        await page.locator(".metal-card").evaluateAll((all) => all.map((card) => card.hasAttribute("inert"))),
      ).toEqual([false, true]);
      await browser.close();
    });

    // WebKit's Tab goes to fields alone, unless the Mac is set to have it go to buttons.
    if (name === "chromium")
      test(`${name}: Shift-Tab from the prompt goes to the last card, and Tab back`, async () => {
        const browser = await engine.launch({ headless: true });
        const page = await open(browser);
        const { at } = await lay(page);
        await inPage(page, (ink) => ink.solo(true));
        await stand(page, at);
        await page.locator("#prompt").focus();
        await page.keyboard.press("Shift+Tab");
        expect(await page.evaluate(() => document.activeElement!.className)).toBe("acpmux-tour-start");
        await page.keyboard.press("Tab");
        expect(await page.evaluate(() => document.activeElement!.id)).toBe("prompt");
        expect(await inPage(page, (ink) => ink.moved())).toBe(0);
        await browser.close();
      });

    test(`${name}: a tour in another agent's message starts nothing here`, async () => {
      const browser = await engine.launch({ headless: true });
      const page = await open(browser);
      await page.evaluate((words) => (window as any).__metalInk.answer(words), `See the garden.\n\n${CARDS[4]}`);
      const { id } = (await inPage(page, (ink) => ink.rows())).find(({ k }) => k === "received")!;
      await page.evaluate((id) => (window as any).__metalInk.press(id), id);
      const [tour] = await cards(page);
      expect(tour!.as).toBe("tour");
      await inPage(page, (ink) => ink.solo(true));
      await stand(page, [{ id: tour!.live!.id, x: 100, y: 200, w: 600 }]);
      expect(await page.locator(LAID).count()).toBe(1);
      expect(await page.locator(`${LAID} .acpmux-tour-start`).count()).toBe(0);
      await browser.close();
    });
  }
});
