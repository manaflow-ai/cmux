// The composer hat (subagents/SubagentTray.tsx) and the composer card under it are one glass, lit
// once from above (bottomStack.css; Leo's image of 2026-11-05, the hat over the composer). With a
// hat that draws a card joined to the docked card, the hat's top takes the card's material light (the
// specular line, the soft band into the top corners and the sheen), and the card gives up its own top
// light, keeping only the return along its bottom. Over art under Plain glass the hat's frost is the
// card's vivid one. Reduce Transparency, Lens over art and the gallery's `cards` look keep what they
// drew; a card with no hat keeps its own top light.
//
// Before: the card's bright top line and sheen ran across the middle of the stack, under the hat, and
// the hat's top drew only the hairline.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
// Locally: CMUX_BROWSER_TESTS=1 bun test test/composer-hat-material.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("composer-hat-material.test.ts", async () => {
  const HARNESS = "/test/browser/composer-hat-material.html";
  setDefaultTimeout(120_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("composer-hat-material: skipping (run `bunx playwright install chromium`)");
    describe.skip("composer hat material", () => test("chromium", () => {}));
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
    await warmViteServer(vite, HARNESS);
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  async function open(
    colorScheme: "light" | "dark",
    attributes: Record<string, string>,
    contrast: "more" | "no-preference" = "no-preference",
  ): Promise<Page> {
    const page = await browser!.newPage({
      viewport: { width: 420, height: 400 },
      deviceScaleFactor: 2,
      colorScheme,
      contrast,
    });
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}${HARNESS}`);
    await page.waitForFunction(() => document.documentElement.dataset.harnessReady === "1");
    // shared/styles.css sets `color-scheme: dark` on the root, which would keep a light case on the
    // dark branch of every light-dark(): pin the case's own scheme (review F1 of #39400).
    await page.evaluate(
      ({ attributes, colorScheme }) => {
        for (const [name, value] of Object.entries(attributes)) document.documentElement.setAttribute(name, value);
        document.documentElement.style.colorScheme = colorScheme;
      },
      { attributes, colorScheme },
    );
    // The card's box-shadow eases between looks (HOVER GLASS RING, #51652), so pinning the case's
    // scheme above starts a fade from the root's dark look; read the look a case rests in, not a
    // mid-fade oklab() list. Transitions only: a spinner never finishes.
    await page.evaluate(() =>
      Promise.all(
        document
          .getAnimations()
          .filter((animation) => animation instanceof CSSTransition)
          .map((animation) => animation.finished.catch(() => undefined)),
      ),
    );
    return page;
  }

  const style = (page: Page, id: string) =>
    page.evaluate((id) => {
      const computed = getComputedStyle(document.getElementById(id)!);
      return { shadow: computed.boxShadow, backdrop: computed.backdropFilter };
    }, id);

  /** The alpha of the color right before `geometry` in a computed box-shadow list, or -1 when absent. */
  function layerAlpha(shadow: string, geometry: string): number {
    for (const layer of shadow.split(/,(?![^()]*\))/)) {
      if (!layer.includes(geometry)) continue;
      const color = layer.match(/color\(srgb [\d.e-]+ [\d.e-]+ [\d.e-]+(?: \/ ([\d.e-]+))?\)|rgba?\([^)]*\)/);
      if (!color) return -1;
      if (color[0].startsWith("color(")) return color[1] === undefined ? 1 : Number(color[1]);
      const parts = color[0].match(/[\d.]+/g)!;
      return parts.length > 3 ? Number(parts[3]) : 1;
    }
    return -1;
  }

  const SPECULAR_BAND = "1px 1.5px 1px -1px inset";
  const RETURN_BAND = "-1px -1px 1px -1px inset";
  const SHEEN = "0px 16px 20px -16px inset";
  const windows: { name: string; attributes: Record<string, string> }[] = [
    { name: "an opaque window", attributes: {} },
    { name: "art under Plain glass", attributes: { "data-cmux-see-through": "", "data-glass": "plain" } },
  ];

  for (const colorScheme of ["light", "dark"] as const)
    for (const window of windows)
      test(`${colorScheme}, ${window.name}, Increase Contrast: the hat's top is lit and the card under it is not`, async () => {
        const page = await open(colorScheme, { ...window.attributes, "data-theme": colorScheme }, "more");
        const hat = await style(page, "hat");
        const hatted = await style(page, "hatted");
        const bare = await style(page, "bare");
        // The hat draws the card's light, at the card's glint: the same band and sheen as a bare card.
        expect(layerAlpha(hat.shadow, SPECULAR_BAND), "hat specular band").toBeGreaterThan(0.2);
        expect(layerAlpha(hat.shadow, SHEEN), "hat sheen").toBeGreaterThan(0.03);
        expect(layerAlpha(hat.shadow, SPECULAR_BAND)).toBeCloseTo(layerAlpha(bare.shadow, SPECULAR_BAND), 3);
        expect(layerAlpha(hat.shadow, SHEEN)).toBeCloseTo(layerAlpha(bare.shadow, SHEEN), 3);
        // The card under it: no top light at the join, its return along the bottom kept.
        expect(layerAlpha(hatted.shadow, SPECULAR_BAND), "card band under the hat").toBe(-1);
        expect(layerAlpha(hatted.shadow, SHEEN), "card sheen under the hat").toBe(-1);
        expect(layerAlpha(hatted.shadow, RETURN_BAND), "card return").toBeGreaterThan(0.05);
        // A card with no hat keeps its own top light.
        expect(layerAlpha(bare.shadow, SPECULAR_BAND), "bare card band").toBeGreaterThan(0.2);
        await page.close();
      });

  // The borderless chat composer (#60450, Lucas 2026-11-26: "remove the border from the agent chat, and
  // make it have a shadow instead"): outside Increase Contrast the card draws no ring and no light rim,
  // only its depth, with a hat over it or not. A joined hat gives up only its outline there, so its top
  // keeps the stack's material light, the same light a standalone stack card draws.
  for (const colorScheme of ["light", "dark"] as const)
    for (const window of windows)
      test(`${colorScheme}, ${window.name}: the borderless card draws no light, and the hat keeps the stack's (#60450)`, async () => {
        const page = await open(colorScheme, { ...window.attributes, "data-theme": colorScheme });
        const hat = await style(page, "hat");
        const goal = await style(page, "goal");
        for (const id of ["bare", "hatted"]) {
          const card = await style(page, id);
          for (const geometry of [SPECULAR_BAND, RETURN_BAND, SHEEN])
            expect(layerAlpha(card.shadow, geometry), `${id} ${geometry}`).toBe(-1);
          expect(card.shadow, `${id} keeps its depth`).not.toBe("none");
        }
        expect(layerAlpha(hat.shadow, SPECULAR_BAND), "hat specular band").toBeGreaterThan(0.2);
        expect(layerAlpha(hat.shadow, SHEEN), "hat sheen").toBeGreaterThan(0.03);
        expect(layerAlpha(hat.shadow, SPECULAR_BAND)).toBeCloseTo(layerAlpha(goal.shadow, SPECULAR_BAND), 3);
        expect(layerAlpha(hat.shadow, SHEEN)).toBeCloseTo(layerAlpha(goal.shadow, SHEEN), 3);
        await page.close();
      });

  for (const colorScheme of ["light", "dark"] as const)
    test(`${colorScheme}, art under Plain glass: the hat's frost is the card's vivid one`, async () => {
      const page = await open(colorScheme, { "data-cmux-see-through": "", "data-glass": "plain" });
      const hat = await style(page, "hat");
      const hatted = await style(page, "hatted");
      expect(hat.backdrop).toContain("saturate(1.6)");
      expect(hat.backdrop).toBe(hatted.backdrop);
      await page.close();
    });

  const materialModes: { name: string; attributes: Record<string, string> }[] = [
    { name: "opaque", attributes: {} },
    { name: "wallpaper", attributes: { "data-cmux-see-through": "", "data-glass": "plain" } },
    { name: "Lens", attributes: { "data-cmux-see-through": "", "data-glass": "lens" } },
    { name: "Spectrum", attributes: { "data-cmux-see-through": "", "data-glass": "spectrum" } },
    { name: "reduced", attributes: { "data-cmux-see-through": "", "data-reduce-transparency": "" } },
    {
      name: "reduced Lens",
      attributes: { "data-cmux-see-through": "", "data-glass": "lens", "data-reduce-transparency": "" },
    },
  ];
  for (const colorScheme of ["light", "dark"] as const)
    for (const mode of materialModes)
      test(`${colorScheme}, ${mode.name}: stacked cards share the composer's material`, async () => {
        const page = await open(colorScheme, mode.attributes);
        const materials = await page.evaluate(() =>
          ["bare", "hat", "goal", "question", "pinned"].map((id) => {
            const style = getComputedStyle(document.getElementById(id)!);
            return { fill: style.backgroundColor, image: style.backgroundImage, frost: style.backdropFilter };
          }),
        );
        expect(materials[0]!.fill !== "rgba(0, 0, 0, 0)" || materials[0]!.image !== "none").toBe(true);
        for (const material of materials.slice(1)) expect(material).toEqual(materials[0]!);
        await page.close();
      });

  for (const colorScheme of ["light", "dark"] as const)
    test(`${colorScheme}, Increase Contrast: standalone stack cards share the composer's edge light`, async () => {
      const page = await open(
        colorScheme,
        {
          "data-cmux-see-through": "",
          "data-glass": "plain",
          "data-theme": colorScheme,
        },
        "more",
      );
      const bare = await style(page, "bare");
      for (const id of ["goal", "question", "pinned"]) {
        const card = await style(page, id);
        for (const geometry of [SPECULAR_BAND, RETURN_BAND, SHEEN]) {
          expect(layerAlpha(card.shadow, geometry), `${id} ${geometry}`).toBeCloseTo(
            layerAlpha(bare.shadow, geometry),
            3,
          );
        }
      }
      await page.close();
    });

  test("settled question wrappers release the opacity effects that isolate their glass", async () => {
    const page = await open("dark", { "data-cmux-see-through": "", "data-glass": "plain" });
    await page.waitForFunction(() =>
      [...document.querySelectorAll(".acpmux-dock *")].every((node) =>
        node.getAnimations().every((animation) => animation.playState !== "running"),
      ),
    );
    const retained = await page.evaluate(() => {
      const roots: string[] = [];
      for (const id of ["pinned", "question"]) {
        for (let node = document.getElementById(id)!.parentElement; node; node = node.parentElement) {
          for (const animation of node.getAnimations()) {
            const effect = animation.effect;
            if (
              effect instanceof KeyframeEffect &&
              effect.getComputedTiming().progress !== null &&
              effect.getKeyframes().some((frame) => frame.opacity !== undefined)
            ) {
              roots.push(`${id}: ${node.className}`);
            }
          }
        }
      }
      return roots;
    });
    expect(retained).toEqual([]);
    await page.close();
  });

  test("system Reduce Transparency clears frost on every stacked card over Lens", async () => {
    const page = await open("dark", { "data-cmux-see-through": "", "data-glass": "lens" });
    const cdp = await page.context().newCDPSession(page);
    await cdp.send("Emulation.setEmulatedMedia", {
      features: [{ name: "prefers-reduced-transparency", value: "reduce" }],
    });
    const frosts = await page.evaluate(() =>
      ["bare", "hat", "goal", "question", "pinned"].map(
        (id) => getComputedStyle(document.getElementById(id)!).backdropFilter,
      ),
    );
    expect(frosts.every((frost) => frost === "none")).toBe(true);
    await page.close();
  });

  const kept: { name: string; attributes: Record<string, string> }[] = [
    { name: "Reduce Transparency", attributes: { "data-cmux-see-through": "", "data-reduce-transparency": "" } },
    { name: "Lens over art", attributes: { "data-cmux-see-through": "", "data-glass": "lens" } },
    { name: "the cards look", attributes: { "data-bottom-stack": "cards" } },
  ];
  for (const { name, attributes } of kept)
    test(`${name}: the hat draws no material light`, async () => {
      const page = await open("dark", { ...attributes, "data-theme": "dark" });
      const hat = await style(page, "hat");
      expect(layerAlpha(hat.shadow, SPECULAR_BAND)).toBe(-1);
      expect(layerAlpha(hat.shadow, SHEEN)).toBe(-1);
      await page.close();
    });
});
