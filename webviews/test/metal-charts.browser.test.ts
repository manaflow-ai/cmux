// The app's Metal transcript draws a chart or a diagram from a picture: the page draws it out of sight for an ask
// (metalRows/charts.ts) and sends it, with what its card says and which buttons it has. Drawn beside the page's own cards
// in a real browser (browser/metal-ink.harness.tsx) with the renderers the app ships, in each one's own colours.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { PNG } from "pngjs";
import { chromium, webkit, type Browser, type Page } from "playwright";
import type { MetalInkPage } from "./browser/metal-ink.harness";
import type { MetalChart } from "../src/agent-session/acpmux/metalRows/md/schema";
import type { MetalPic } from "../src/agent-session/acpmux/metalRows/schema";
import { apart } from "./support/apart";
import { devHighlightWorker } from "./support/devHighlightWorker";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("metal-charts.browser.test.ts", async () => {
  const fence = (lang: string, code: string) => ["```" + lang, code, "```"].join("\n");
  const FLOW =
    "flowchart LR\n  Sow[Sow the ferns] --> Damp{Damp?}\n  Damp -->|yes| Wait[Wait a day]\n  Damp -->|no| Water";
  const BARS = JSON.stringify({
    width: 240,
    height: 120,
    data: { values: [3, 7, 5].map((beds, at) => ({ plant: ["Beans", "Moss", "Ferns"][at], beds })) },
    mark: "bar",
    encoding: { x: { field: "plant", type: "nominal" }, y: { field: "beds", type: "quantitative" } },
  });
  const LINE = JSON.stringify({ type: "line", labels: ["Mon", "Tue"], series: [{ name: "wet", values: [12, 14] }] });
  const REFUSED = "flowchart LR\n  Sow[[[ -->";
  /// A paragraph over each: the chart of `CHARTS[n]` is the reply's block `2n + 1`.
  const CHARTS = [fence("mermaid", FLOW), fence("vega-lite", BARS), fence("chart", LINE), fence("mermaid", REFUSED)];
  const REPLY = CHARTS.map((chart, at) => `Bed ${at}:\n\n${chart}`).join("\n\n");
  const at = (chart: number) => `${chart * 2 + 1}`;

  setDefaultTimeout(120_000);
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  const LIBRARIES: Record<string, string[]> = {
    ondine: ["ondine.min.js"],
    mermaid: ["mermaid.min.js"],
    vega: ["vega.min.js", "vega-lite.min.js"],
  };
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
    await warmViteServer(vite, "/test/browser/metal-ink.html");
  });
  afterAll(() => vite?.close());

  /// The harness's page, with the scripts the host serves; `without` is one it cannot.
  async function open(browser: Browser, without?: string): Promise<Page> {
    const page = await browser.newPage({ viewport: { width: 900, height: 2_400 }, deviceScaleFactor: 2 });
    await page.route("**/__lib/*.js", async (route) => {
      const name = path.basename(new URL(route.request().url()).pathname, ".js");
      const files = name === without ? undefined : LIBRARIES[name];
      if (!files) return route.fulfill({ status: 404 });
      const from = path.resolve(webviews, "../Resources/markdown-viewer");
      const texts = await Promise.all(files.map((file) => Bun.file(path.join(from, file)).text()));
      await route.fulfill({ contentType: "text/javascript", body: texts.join("\n") });
    });
    const { port } = vite!.httpServer!.address() as { port: number };
    // The server may gather its packages anew while a page loads, whose addresses for them fail then.
    const failed: string[] = [];
    page.on("pageerror", ({ message }) => failed.push(message));
    page.on("response", (answer) => void (answer.status() >= 500 && failed.push(`${answer.status()} ${answer.url()}`)));
    for (let load = 0; load < 3; load += 1) {
      await page.goto(`http://127.0.0.1:${port}/test/browser/metal-ink.html`);
      if (await page.evaluate(() => "__metalInk" in window)) return page;
      console.log("the harness did not load:", failed);
    }
    throw new Error(`the harness did not load: ${failed.join("; ")}`);
  }
  const inPage = <Out>(page: Page, run: (ink: MetalInkPage) => Out | Promise<Out>) =>
    page.evaluate(`(${run.toString()})(window.__metalInk)`) as Promise<Out>;
  const show = (page: Page, ...replies: string[]) =>
    page.evaluate((replies) => (window as any).__metalInk.show([], ...replies), replies);
  const reply = async (page: Page) =>
    (await inPage(page, (ink) => ink.rows())).filter((row) => row.k === "text").at(-1)!;
  const charts = async (page: Page): Promise<MetalChart[]> =>
    (await reply(page)).md!.flatMap((block) => (block.b === "c" && block.chart ? [block.chart] : []));
  const pictures = (page: Page, pics: string[]): Promise<MetalPic[]> =>
    page.evaluate((pics) => (window as any).__metalInk.pictures(pics), pics);
  const press = async (page: Page, chart: number, tool: string) => {
    const detail = { id: (await reply(page)).id, action: `block:${at(chart)}:${tool}` };
    await page.evaluate((detail) => (window as any).__metalInk.tell(detail), detail);
  };
  /// The charts once `done` is true of them.
  const chartsWhen = async (page: Page, done: (charts: MetalChart[]) => boolean): Promise<MetalChart[]> => {
    for (;;) {
      const now = await charts(page);
      if (done(now)) return now;
      await page.evaluate(() => new Promise(requestAnimationFrame));
    }
  };
  /// The page's own cards, once each is drawn or refused.
  const drawn = (page: Page) =>
    page.waitForFunction(
      (count) => document.querySelectorAll(".cv-diagram__chart[data-zoomable], .cv-diagram__error").length === count,
      CHARTS.length,
    );
  const tools = (chart?: MetalChart) => chart!.tools?.map(({ id, icon }) => (icon ? `${id} ${icon}` : id));
  const DRAWN = ["code", "expand view.expand", "save action.save"];

  for (const [name, engine] of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as const) {
    if (!(await probeEngineOrSkip(`metal-charts.browser.test.ts (${name})`, name, engine))) continue;

    // Mermaid 11 draws what Ondine cannot; without Ondine it draws every diagram.
    for (const without of [undefined, "ondine"])
      test(`${name}: a chart's picture is the page's own drawing${without ? ", from Mermaid 11 too" : ""}`, async () => {
        const browser = await engine.launch({ headless: true });
        const page = await open(browser, without);
        await show(page, REPLY);
        const before = await charts(page);
        expect(before.map(({ label }) => label)).toEqual(["mermaid", "vega-lite", "chart", "mermaid"]);
        expect(before.map(({ error }) => error)).toEqual([undefined, undefined, undefined, undefined]);
        for (const chart of before) expect(tools(chart)).toEqual(["code"]);

        const answers = await pictures(
          page,
          before.map(({ pic }) => pic),
        );
        const after = await charts(page);
        expect(after.map(({ pic }) => pic)).toEqual(before.map(({ pic }) => pic));
        await drawn(page);
        const boxes = await page.evaluate(() =>
          [...document.querySelectorAll(".cv-diagram__chart[data-zoomable] svg")].map((svg) => {
            const { x, y, width, height } = svg.getBoundingClientRect();
            return { x, y, width, height };
          }),
        );
        expect(boxes).toHaveLength(3);
        for (const [chart, { x, y, width, height }] of boxes.entries()) {
          const pic = answers[chart]!;
          expect([pic.w, pic.h].map(Math.round)).toEqual([width, height].map(Math.round));
          expect(after[chart]).toMatchObject({ w: pic.w, h: pic.h });
          expect(tools(after[chart])).toEqual(DRAWN);
          const image = PNG.sync.read(Buffer.from(pic.data!.split(",")[1]!, "base64"));
          expect([image.width, image.height]).toEqual([pic.w, pic.h].map((side) => Math.round(side * 2)));

          const clip = { x: x - 4, y: y - 4, width: width + 8, height: height + 8 };
          const shots: string[] = [];
          for (const shown of [undefined, pic]) {
            await page.evaluate(([chart, shown]) => (window as any).__metalInk.swap(chart, shown), [
              chart,
              shown,
            ] as const);
            const shot = await page.screenshot({ clip });
            const { CMUX_HOVER_CAPTURE_DIR: kept } = process.env;
            const file = `chart-${name}-${without ? "mermaid-" : ""}${chart}-${shown ? "app" : "page"}.png`;
            if (kept) await Bun.write(path.join(kept, file), shot);
            shots.push(shot.toString("base64"));
          }
          const off = await apart(page, shots, { radius: 2, solid: 60 });
          console.log(name, without ?? "", chart, off);
          // A thin line whose place is between two pixels is paler in one of the two.
          expect(off).toBeLessThan(0.02);
        }

        // The refused one says what the page's card says, over its source.
        expect(answers[3]).toMatchObject({ w: 0, h: 0 });
        expect(answers[3]).not.toHaveProperty("data");
        expect(after[3]).not.toHaveProperty("tools");
        expect(after[3]!.error).toBe((await page.locator(".cv-diagram__error").textContent()) ?? "");
        await browser.close();
      });

    test(`${name}: a chart's buttons, another theme's picture, and an ask that comes before its reply`, async () => {
      const browser = await engine.launch({ headless: true });
      const page = await open(browser);
      await page.evaluate(() => void (document.documentElement.dataset.theme = "dark"));
      await show(page, REPLY);
      const all = await charts(page);
      const [, before] = all;
      const pics = all.map(({ pic }) => pic);
      await pictures(page, pics);

      await press(page, 1, "code");
      const [, shown] = await chartsWhen(page, (now) => now[1]!.code === true);
      expect(tools(shown)).toEqual(["code"]);
      expect(shown!.tools![0]!.label).not.toBe(before!.tools![0]!.label);
      await press(page, 1, "code");
      const [, back] = await chartsWhen(page, (now) => !now[1]!.code);
      expect(tools(back)).toEqual(DRAWN);

      await press(page, 1, "expand");
      await page.locator("[role=dialog] svg").first().waitFor();
      await page.keyboard.press("Escape");
      await page.locator("[role=dialog]").waitFor({ state: "detached" });

      await press(page, 1, "save");
      const [, saved] = await chartsWhen(page, (now) => tools(now[1])!.includes("save action.confirm"));
      expect(saved!.pic).toBe(pics[1]!);
      const [file] = await inPage(page, (ink) => ink.files());
      expect(file).toMatchObject({ suggestedName: "vega-lite", kind: "svg" });
      expect(file!.text).toStartWith("<svg");

      await page.evaluate(() => void (document.documentElement.dataset.theme = "light"));
      const light = await chartsWhen(page, (now) => now.every(({ pic }, n) => pic !== pics[n]));
      const [repainted] = await pictures(page, [light[0]!.pic]);
      expect(repainted!.data).toStartWith("data:image/png");
      await page.close();

      // An app that has the chat's rows from before asks at once.
      const again = await open(browser);
      await again.evaluate(() => void (document.documentElement.dataset.theme = "light"));
      await show(again, "The first bed.");
      const answered = pictures(again, [light[0]!.pic]);
      await show(again, "The first bed.", REPLY);
      expect((await charts(again))[0]!.pic).toBe(light[0]!.pic);
      expect(await answered).toMatchObject([{ id: light[0]!.pic, w: repainted!.w, h: repainted!.h }]);
      await browser.close();
    });
  }
});
