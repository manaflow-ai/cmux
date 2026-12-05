// The New Tab card and its suggestions stand one contrast step off the page on every dark theme, black
// included, with Liquid Glass on or off (newtab/screen.css, THE DARK CARD IS ONE CONTRAST STEP OFF ITS PAGE).
// The card is borderless and its drop shows nothing on a dark page, so its fill is its only separation.
//
// Before: the fill was the text at 4.5% mixed in gamma-encoded sRGB, whose luminance step collapses toward
// black: 1.06:1 on a black page (#0a0a0a on #000) and 1.04:1 under the see-through glass's share (#080808,
// the person's screenshot), against 1.12:1 on a #1e1e1e page. Glass was never the cause: on an opaque window
// the card was the same solid with glass on or off.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

type Rgb = [number, number, number];
type Rgba = [number, number, number, number];

await requireBrowserLane("newtab-card-contrast.test.ts", async () => {
  setDefaultTimeout(120_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("newtab-card-contrast: skipping (run `bunx playwright install chromium`)");
    describe.skip("newtab card contrast", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false, watch: { ignored: () => true } },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/test/browser/composer-rim.html");
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const encode = (c: number) => (c <= 0.0031308 ? 12.92 * c : 1.055 * c ** (1 / 2.4) - 0.055);
  const decode = (c: number) => (c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4);

  /** A computed color (`rgb()`, `color(srgb …)` or `color(srgb-linear …)`) as 0-1 sRGB channels and alpha. */
  function parse(color: string): Rgba {
    const numbers = [...color.matchAll(/-?[\d.]+(?:e-?\d+)?/g)].map((match) => Number(match[0]));
    if (color.startsWith("color(srgb-linear"))
      return [encode(numbers[0]!), encode(numbers[1]!), encode(numbers[2]!), numbers[3] ?? 1];
    if (color.startsWith("color(srgb")) return [numbers[0]!, numbers[1]!, numbers[2]!, numbers[3] ?? 1];
    if (color.startsWith("rgb")) return [numbers[0]! / 255, numbers[1]! / 255, numbers[2]! / 255, numbers[3] ?? 1];
    throw new Error(`unparsed color ${color}`);
  }

  const over = (top: Rgba, under: Rgb): Rgb => [0, 1, 2].map((i) => top[i]! * top[3] + under[i]! * (1 - top[3])) as Rgb;
  const luminance = ([r, g, b]: Rgb) => 0.2126 * decode(r) + 0.7152 * decode(g) + 0.0722 * decode(b);
  function contrast(a: Rgb, b: Rgb): number {
    const [hi, lo] = [luminance(a), luminance(b)].sort((x, y) => y - x);
    return (hi! + 0.05) / (lo! + 0.05);
  }

  // Dark pages from black up: the reported black, a near black, the gray the card was designed on, a
  // colored one with soft text (Solarized Dark) and a warm one (0x96f).
  const themes = {
    black: { page: [0, 0, 0], text: [224, 224, 224] },
    "near black": { page: [17, 17, 17], text: [230, 230, 230] },
    gray: { page: [30, 30, 30], text: [236, 236, 236] },
    solarized: { page: [0, 43, 54], text: [131, 148, 150] },
    "0x96f": { page: [38, 36, 39], text: [252, 252, 250] },
  } as const;
  const modes = [
    { name: "opaque, glass on", seeThrough: false, glass: "plain", reduced: false },
    { name: "opaque, glass off", seeThrough: false, glass: "off", reduced: false },
    { name: "see-through, glass on", seeThrough: true, glass: "plain", reduced: false },
    { name: "see-through, glass off", seeThrough: true, glass: "off", reduced: false },
    { name: "Reduce Transparency", seeThrough: true, glass: "plain", reduced: true },
  ] as const;

  async function open(theme: keyof typeof themes): Promise<Page> {
    const page = await browser!.newPage({ viewport: { width: 420, height: 480 } });
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}/test/browser/composer-rim.html`);
    await page.waitForFunction(() => document.documentElement.dataset.harnessReady === "1");
    await page.evaluate(({ page, text }) => {
      const root = document.documentElement;
      root.style.colorScheme = "dark";
      root.dataset.theme = "dark";
      root.style.setProperty("--cmux-surface-solid", `rgb(${page.join(", ")})`);
      root.style.setProperty("--agent-text", `rgb(${text.join(", ")})`);
      root.style.setProperty("--cmux-text", `rgb(${text.join(", ")})`);
      root.style.setProperty("--agent-page-bg", "transparent");
      // New Tab's composer sits in `.nt-screen` (newtab/screen.css); the harness draws it bare.
      const composer = document.getElementById("newtab")!.closest(".nt-composer")!;
      const screen = document.createElement("div");
      screen.className = "nt-screen";
      composer.replaceWith(screen);
      screen.append(composer);
    }, themes[theme]);
    return page;
  }

  /** The card's and the suggestions' fills as drawn over the page: the underlay, then the tint layer. */
  function drawn(page: Page): Promise<{ id: string; color: string; image: string }[]> {
    return page.evaluate(() =>
      ["newtab", "popover"].map((id) => {
        const style = getComputedStyle(document.getElementById(id)!);
        return { id, color: style.backgroundColor, image: style.backgroundImage };
      }),
    );
  }

  for (const theme of Object.keys(themes) as (keyof typeof themes)[])
    test(`${theme}: the card and its suggestions stand one step off the page, glass on and off`, async () => {
      const page = await open(theme);
      const ground = themes[theme].page.map((channel) => channel / 255) as Rgb;
      try {
        for (const mode of modes) {
          await page.evaluate(({ seeThrough, glass, reduced }) => {
            const root = document.documentElement;
            root.toggleAttribute("data-cmux-see-through", seeThrough);
            root.toggleAttribute("data-reduce-transparency", reduced);
            root.dataset.glass = glass;
          }, mode);
          for (const { id, color, image } of await drawn(page)) {
            const tint = image.match(/(?:rgba?|color)\([^)]*\)/)?.[0];
            const underlay = parse(color);
            const shown = tint ? over(parse(tint), over(underlay, ground)) : over(underlay, ground);
            const solid = !tint && underlay[3] === 1;
            const ratio = contrast(shown, ground);
            const where = `${theme}, ${mode.name}, ${id}: ${ratio.toFixed(3)}:1`;
            // The step, 1.14:1 (--nt-card-step), less a level of 8-bit rounding; through glass its share
            // of it. Before, black read 1.06:1 solid and 1.04:1 through the glass.
            expect(ratio, where).toBeGreaterThanOrEqual(solid ? 1.13 : 1.08);
            // Still a small step, not a slab.
            expect(ratio, where).toBeLessThan(1.2);
            expect(luminance(shown), `${where} is lighter than the page`).toBeGreaterThan(luminance(ground));
          }
        }
      } finally {
        await page.close();
      }
    });

  test("the step is the same on every dark page: black separates as much as the gray the card was designed on", async () => {
    const solid: Record<string, number> = {};
    for (const theme of Object.keys(themes) as (keyof typeof themes)[]) {
      const page = await open(theme);
      const ground = themes[theme].page.map((channel) => channel / 255) as Rgb;
      const [card] = await drawn(page);
      solid[theme] = contrast(over(parse(card!.color), ground), ground);
      await page.close();
    }
    const ratios = Object.values(solid);
    expect(Math.max(...ratios) - Math.min(...ratios), JSON.stringify(solid)).toBeLessThan(0.02);
  });
});
