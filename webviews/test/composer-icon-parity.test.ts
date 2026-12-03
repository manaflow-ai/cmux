// The composer's + draws as Stop and the mic beside it do: the same glyph size, line weight, colour
// at rest and hover pill and ink (cmux#66236; the person: "plus sign is a bit too bright white… it
// needs to be the same size and same color as the other icons right?"). #52622 gave + the shield's
// 18 px box at the icons' 1.25 line in a later rule than the shared one, so a test that read only the
// shared rule kept passing while + drew bigger and brighter; and the chips' chevron rule held +'s
// glyph muted under the pointer. Two guards:
//  - every stylesheet rule that sizes or weights + takes the composer's action glyph tokens
//    (--acpmux-composer-trail-glyph, --acpmux-composer-trail-stroke), never a number or another box;
//  - in the browser lane, the gallery's running chat measures +, Stop and the mic in both looks.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { readdirSync, readFileSync, statSync } from "node:fs";
import path from "node:path";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";

const acpmux = path.resolve(import.meta.dir, "../src/agent-session/acpmux");

function shippedCSS(dir: string): string[] {
  const out: string[] = [];
  for (const name of readdirSync(dir)) {
    const full = path.join(dir, name);
    if (statSync(full).isDirectory()) out.push(...shippedCSS(full));
    else if (name.endsWith(".css") && !name.includes(".gallery.")) out.push(full);
  }
  return out;
}

/** Each rule of a stylesheet as its selector and body, comments gone, @media blocks flattened. */
function rules(source: string): { selector: string; body: string }[] {
  const text = source.replace(/\/\*[\s\S]*?\*\//g, "");
  const out: { selector: string; body: string }[] = [];
  const re = /([^{}]+)\{([^{}]*)\}/g;
  for (let m = re.exec(text); m; m = re.exec(text)) {
    const selector = m[1]!.replace(/@[^{;]*$/, "").trim();
    out.push({ selector: selector.replace(/^.*\{/, "").trim(), body: m[2]! });
  }
  return out;
}

describe("composer + takes the action glyph tokens", () => {
  test("no rule draws + at another size or line weight", () => {
    const off: string[] = [];
    let shared = 0;
    for (const file of shippedCSS(acpmux))
      for (const { selector, body } of rules(readFileSync(file, "utf8"))) {
        // Only the + button's own glyph, never its menu's rows.
        const plusGlyph = selector
          .split(",")
          .some(
            (part) =>
              /\.acpmux-composer-plus\b[^,]*(?:\bsvg\b|\.acpmux-icon\b)/.test(part) && !/acpmux-menu/.test(part),
          );
        if (!plusGlyph) continue;
        // New Tab's icon column arms (tiles, app icon, dock) draw their own tile around each leading
        // glyph; they are an experiment's arms, not the composer's shipped look.
        if (/data-icon-column/.test(selector)) continue;
        const where = `${path.relative(acpmux, file)}: ${selector.replace(/\s+/g, " ").slice(0, 120)}`;
        for (const [prop, token] of [
          ["width", "--acpmux-composer-trail-glyph"],
          ["height", "--acpmux-composer-trail-glyph"],
          ["stroke-width", "--acpmux-composer-trail-stroke"],
        ] as const) {
          const value = body.match(new RegExp(`(?:^|[;\\s])${prop}\\s*:\\s*([^;]+)`))?.[1]?.trim();
          if (value !== undefined && value !== `var(${token})`) off.push(`${where} sets ${prop}: ${value}`);
        }
        if (/stroke-width\s*:\s*var\(--acpmux-composer-trail-stroke\)/.test(body)) shared++;
      }
    expect(off).toEqual([]);
    expect(shared, "+ shares the trailing glyphs' rule").toBeGreaterThanOrEqual(1);
  });
});

await requireBrowserLane("composer-icon-parity.test.ts", async () => {
  setDefaultTimeout(300_000);
  const ENTRY = "agent-pane.feel-tray";
  const VARIANT = "one"; // a running turn: Stop holds the send slot, beside the mic
  const { chromium } = await import("playwright");
  const { createServer } = await import("vite");
  let server: Awaited<ReturnType<typeof createServer>>;
  let browser: Awaited<ReturnType<typeof chromium.launch>>;
  beforeAll(async () => {
    server = await createServer({
      root: path.resolve(import.meta.dir, ".."),
      configFile: path.resolve(import.meta.dir, "../vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await server.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(server, ENTRY, { browser, params: { variant: VARIANT } });
  });
  afterAll(async () => {
    await browser?.close();
    await server?.close();
  });

  for (const look of ["claude", "codex"] as const)
    test(`${look}: + draws as Stop and the mic do`, async () => {
      const port = (server.httpServer!.address() as { port: number }).port;
      const page = await browser.newPage({
        viewport: { width: 900, height: 720 },
        deviceScaleFactor: 2,
        reducedMotion: "reduce",
      });
      try {
        await installPaintedFrames(page);
        await page.goto(`http://127.0.0.1:${port}${galleryFrame(ENTRY, { variant: VARIANT, width: "normal" })}`);
        await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
        if (look === "codex") {
          await page.evaluate(async () => {
            const source = "/gallery/src/agent-session/acpmux/composerLook.ts";
            const { setPreviewComposerLook } = await import(/* @vite-ignore */ source);
            setPreviewComposerLook("codex");
          });
          await page.locator('.acpmux-composer[data-composer-look="codex"]').waitFor();
        }
        await page.addStyleTag({ content: ".acpmux-composer * { transition: none !important; }" });
        const PLUS = ".acpmux-composer .acpmux-composer-plus .acpmux-picker-button";
        const MIC = ".acpmux-composer .acpmux-composer-actions .acpmux-mic";
        const STOP = ".acpmux-composer .acpmux-composer-actions .acpmux-send.acpmux-cancel";
        await page.locator(STOP).waitFor();
        const read = (selector: string) =>
          page.evaluate((sel) => {
            const button = document.querySelector<HTMLElement>(sel)!;
            const svg = button.querySelector("svg")!;
            const glyph = svg.getBoundingClientRect();
            const style = getComputedStyle(svg);
            return {
              glyph: `${glyph.width.toFixed(1)}x${glyph.height.toFixed(1)}`,
              stroke: style.strokeWidth,
              color: style.color,
              background: getComputedStyle(button).backgroundColor,
            };
          }, selector);
        await page.evaluate(() => window.cmuxPaintFrame());
        const [plus, mic, stop] = [await read(PLUS), await read(MIC), await read(STOP)];
        const off: string[] = [];
        for (const [name, other] of [
          ["the mic", mic],
          ["Stop", stop],
        ] as const) {
          if (plus.glyph !== other.glyph) off.push(`+'s glyph is ${plus.glyph}, ${name}'s ${other.glyph}`);
          if (plus.stroke !== other.stroke) off.push(`+'s line is ${plus.stroke}, ${name}'s ${other.stroke}`);
        }
        // Codex's look draws Stop on its own soft disc, so + matches the mic's ink there.
        if (plus.color !== mic.color) off.push(`+'s ink at rest is ${plus.color}, the mic's ${mic.color}`);
        await page.hover(PLUS);
        await page.evaluate(() => window.cmuxPaintFrame());
        const plusHover = await read(PLUS);
        await page.hover(MIC);
        await page.evaluate(() => window.cmuxPaintFrame());
        const micHover = await read(MIC);
        if (plusHover.color !== micHover.color)
          off.push(`+'s ink under the pointer is ${plusHover.color}, the mic's ${micHover.color}`);
        if (plusHover.background !== micHover.background)
          off.push(`+'s hover fill is ${plusHover.background}, the mic's ${micHover.background}`);
        expect(off).toEqual([]);
      } finally {
        await page.close();
      }
    });
});
