// l10n-allow-file: gallery fixture names are test data.
// The composer hat's crown header on the composer's icons (Leo, 2026-12-13, on a finished subagent's
// "8s ✓ | eye-slash sidebar" above the composer's Stop and mic: "yo this isn't centered with the icons!").
// His shot measured the time, the check and the icons on one centre line already (within 0.25pt); what was off
// was the columns: the bar's 24px Hide and Panel boxes, a half step apart, put the sidebar icon 2pt right of the
// mic and the eye-slash 8pt right of Stop. crownHat.css gives the bar's trailing controls the composer's
// control box and action gap (cmux#82704); this measures the result in painted pixels.
//
// Real Chromium (Playwright), the gallery's `agent-pane.composer-hat-crown`, in each state the bar shows:
// one finished subagent (Leo's), one running command, a failed one beside a finished one, and the mixed pair:
//   - each part's painted ink (the time, the state glyph, the divider, the chevron) centres on the Hide and
//     Panel icons' line within 0.75px: ink, not boxes, since a box can sit centred with its glyphs low in it;
//   - the bar's last control centres on the mic and the one before it on Stop's column, within 0.5px.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { PNG } from "pngjs";
import { chromium, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("composer-crown-head-align.test.ts", async () => {
  setDefaultTimeout(180_000);
  const ENTRY = "agent-pane.composer-hat-crown";
  const VARIANTS = ["lone-finished", "lone-command", "failed-closed", "mixed-closed"] as const;
  const SCALE = 2;
  const { createServer } = await import("vite");
  let server: Awaited<ReturnType<typeof createServer>>;
  let browser: Browser;

  beforeAll(async () => {
    server = await createServer({
      root: path.resolve(import.meta.dir, ".."),
      configFile: path.resolve(import.meta.dir, "../vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await server.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(server, ENTRY, { browser, params: { variant: VARIANTS[0] } });
  });

  afterAll(async () => {
    await browser?.close();
    await server?.close();
  });

  const open = async (variant: string): Promise<Page> => {
    const port = (server.httpServer!.address() as { port: number }).port;
    const page = await browser.newPage({ viewport: { width: 620, height: 400 }, deviceScaleFactor: SCALE });
    await page.emulateMedia({ colorScheme: "dark", reducedMotion: "reduce" });
    await page.goto(`http://127.0.0.1:${port}${galleryFrame(ENTRY, { variant, width: "normal" })}`);
    await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
    await page.waitForSelector(".acpmux-crown__bar .acpmux-crown__tools");
    // The pointer off the bar: no hover wash under the parts. Wait until nothing in the bar matches
    // :hover, then for two painted frames so the shot sees the unhovered style.
    await page.mouse.move(1, 399);
    await page.waitForFunction(
      () => document.querySelector(".acpmux-crown__bar:hover, .acpmux-crown__bar :hover") === null,
    );
    await page.evaluate(
      () => new Promise<void>((done) => requestAnimationFrame(() => requestAnimationFrame(() => done()))),
    );
    return page;
  };

  /** Each part's box (CSS px, relative to the bar's top), to find its ink in the bar's shot. */
  const parts = (page: Page) =>
    page.evaluate(() => {
      const bar = document.querySelector<HTMLElement>(".acpmux-crown__bar")!;
      const top = bar.getBoundingClientRect().top;
      const left = bar.getBoundingClientRect().left;
      const boxOf = (node: Element | null) => {
        if (!node) return undefined;
        const r = node.getBoundingClientRect();
        if (r.width === 0 || r.height === 0) return undefined;
        return { x: r.left - left, y: r.top - top, w: r.width, h: r.height };
      };
      const out: Record<string, { x: number; y: number; w: number; h: number } | undefined> = {
        name: boxOf(bar.querySelector(".acpmux-crown__name")),
        time: boxOf(bar.querySelector(".acpmux-crown__time")),
        state: boxOf(bar.querySelector(".acpmux-crown__state-slot > *:not([hidden])")),
        divider: boxOf(bar.querySelector(".acpmux-crown__vdiv")),
        hide: boxOf(bar.querySelector(".acpmux-running-tray__tuck > svg")),
        panel: boxOf(bar.querySelector(".acpmux-running-tray__open > svg")),
        chevron: boxOf(bar.querySelector(".acpmux-crown__chev > svg")),
      };
      // The bar's trailing controls as drawn (Hide, Panel or their More, the chevron), left to right.
      const controls = [
        ...bar.querySelectorAll<HTMLElement>(".acpmux-crown__tools .acpmux-crown__tool, .acpmux-crown__chev"),
      ]
        .map((node) => node.getBoundingClientRect())
        .filter((r) => r.width > 0)
        .map((r) => ({ cx: r.left + r.width / 2, w: r.width }));
      // The composer box's trailing controls: the mic last, Stop before it while a turn runs.
      const composer = document.querySelector<HTMLElement>(".acpmux-composer-box")!;
      const half = composer.getBoundingClientRect().left + composer.getBoundingClientRect().width / 2;
      const right = [...composer.querySelectorAll("button")]
        .map((b) => b.getBoundingClientRect())
        .filter((r) => r.width > 0 && r.left > half);
      const mic = right.at(-1)!;
      const stop = right.length > 1 ? right.at(-2)! : undefined;
      // The action gap as laid out (a custom property reads back unresolved, `var(...)`): a probe that wide.
      const probe = document.createElement("div");
      probe.style.cssText = "position:absolute;visibility:hidden;width:var(--acpmux-tray-gap);height:0";
      document.querySelector(".acpmux-running-tray")!.append(probe);
      const gap = probe.getBoundingClientRect().width;
      probe.remove();
      const micCx = mic.left + mic.width / 2;
      return {
        height: bar.getBoundingClientRect().height,
        parts: out,
        controls,
        mic: { cx: micCx, w: mic.width },
        stopColumn: stop ? stop.left + stop.width / 2 : micCx - mic.width - gap,
      };
    });

  /** The vertical centre (CSS px from the bar's top) of the ink inside a box: pixels unlike the bar's ground. */
  const inkCentre = (png: PNG, box: { x: number; y: number; w: number; h: number }): number | undefined => {
    const x0 = Math.max(0, Math.floor(box.x * SCALE));
    const x1 = Math.min(png.width, Math.ceil((box.x + box.w) * SCALE));
    // The whole bar's height in the part's columns, so a glyph spilling its box still counts.
    const at = (x: number, y: number) => {
      const i = (y * png.width + x) * 4;
      return [png.data[i]!, png.data[i + 1]!, png.data[i + 2]!];
    };
    // The ground: the bar's left padding column's middle pixel.
    const ground = at(1, Math.floor(png.height / 2));
    let first = -1;
    let last = -1;
    for (let y = 0; y < png.height; y++) {
      let row = 0;
      for (let x = x0; x < x1; x++) {
        const [r, g, b] = at(x, y);
        const d = Math.abs(r - ground[0]!) + Math.abs(g - ground[1]!) + Math.abs(b - ground[2]!);
        if (d > 36) row += d;
      }
      if (row > 0) {
        if (first < 0) first = y;
        last = y;
      }
    }
    if (first < 0) return undefined;
    // The ink's extent's middle (what an eye reads as the glyph's centre), in CSS px.
    return (first + last + 1) / 2 / SCALE;
  };

  for (const variant of VARIANTS) {
    test(`${variant}: time, state glyph and divider share the icons' centre line`, async () => {
      const page = await open(variant);
      try {
        const { height, parts: boxes, controls, mic, stopColumn } = await parts(page);
        const shot = PNG.sync.read(await page.locator(".acpmux-crown__bar").screenshot({ animations: "disabled" }));
        const ink: Record<string, number | undefined> = {};
        const box: Record<string, number | undefined> = {};
        for (const [name, b] of Object.entries(boxes)) {
          if (!b) continue;
          ink[name] = inkCentre(shot, b);
          box[name] = b.y + b.h / 2;
        }
        console.log(JSON.stringify({ variant, height, box, ink, controls, mic, stopColumn }));
        // The columns: the last control on the mic, the one before it on Stop's, each the mic's width.
        const last = controls.at(-1)!;
        const before = controls.at(-2)!;
        expect({ last: Math.round(Math.abs(last.cx - mic.cx) * 2) / 2 <= 0.5 }).toEqual({ last: true });
        expect({ before: Math.round(Math.abs(before.cx - stopColumn) * 2) / 2 <= 0.5 }).toEqual({ before: true });
        expect(last.w).toBeCloseTo(mic.w, 1);
        const icons = [ink.hide, ink.panel].filter((v): v is number => v !== undefined);
        expect(icons.length).toBeGreaterThan(0);
        const line = icons.reduce((a, b) => a + b, 0) / icons.length;
        for (const name of ["time", "state", "divider", "chevron"] as const) {
          if (ink[name] === undefined) continue;
          expect({ part: name, off: Math.abs(ink[name]! - line) <= 0.75 ? 0 : ink[name]! - line }).toEqual({
            part: name,
            off: 0,
          });
        }
      } finally {
        await page.close();
      }
    });
  }
});
