// `cmux.acpmux.rowInsetPx` (transcript/RowInsetPx.ts): with the flag, the thread takes the column's insets once and the
// rows sit --cv-lead in from it (conversation.css `.acpmux-spacer[data-row-inset-px]`) instead of each row's calc. Every row's box must be
// the one the calc gives, in every column state the pane has (the minimap's and the computer use preview's end room,
// Session Info's push, another Chat Text Width or Full Width, a narrow pane's outset, a scale), and at each width in the
// settled layout, in both engines the app ships on.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import type { Browser, BrowserType, Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("row-inset-px-parity.browser.test.ts", async () => {
  const STATES: {
    name: string;
    main?: Record<string, string>;
    shell?: Record<string, string>;
    vars?: Record<string, string>;
    /// Under this width the state never holds: Session Info pushes only where its column fits (SessionInfo.tsx
    /// sessionInfoStage floats it over the chat otherwise), and a column wider than the pane makes --cv-inset-end
    /// negative, which a padding clamps to 0 and an offset does not.
    minWidth?: number;
  }[] = [
    { name: "default" },
    { name: "minimap", main: { "data-vscode-minimap": "" } },
    { name: "computer use preview", main: { "data-cu-preview": "" } },
    { name: "minimap and preview", main: { "data-vscode-minimap": "", "data-cu-preview": "" } },
    {
      name: "session info push",
      shell: { "data-session-info-chat-placement": "push" },
      vars: { "--acpmux-session-info-shift": "240px", "--acpmux-session-info-column": "560px" },
      minWidth: 560 + 2 * 16,
    },
    {
      name: "chat width 640",
      vars: {
        "--cv-column": "clamp(calc(640px / var(--cmux-ui-scale, 1)), 100%, calc(640px / var(--cmux-ui-scale, 1)))",
      },
    },
    { name: "full width", vars: { "--cv-column": "100%" } },
    { name: "ui scale 1.25", vars: { "--cmux-ui-scale": "1.25", "--cmux-interface-scale": "1.25" } },
  ];
  // Wide, the column's caps, the minimap's 600 step, and under the 298 outset step.
  const WIDTHS = [1400, 923, 700, 601, 599, 360, 300, 290, 240];

  setDefaultTimeout(300_000);
  const playwright = await import("playwright");
  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers: Browser[] = [];
  const url = () =>
    `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}${galleryFrame("agent-pane.chat-width", { variant: "standard" })}`;

  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false, watch: null },
      logLevel: "error",
    });
    await vite.listen();
    const warm = await playwright.chromium.launch({ headless: true });
    await warmGalleryFrame(vite, ["agent-pane.chat-width"], { browser: warm });
    await warm.close();
  });
  afterAll(async () => {
    for (const browser of browsers) await browser.close();
    await vite?.close();
  });

  /// Every mounted row's left and right, per state and width, in CSS px.
  const boxes = async (engine: BrowserType, flag: boolean): Promise<Record<string, number[][]>> => {
    const browser = await engine.launch({ headless: true });
    browsers.push(browser);
    const page: Page = await browser.newPage({ viewport: { width: WIDTHS[0]!, height: 800 } });
    await page.addInitScript((on) => {
      if (on) localStorage.setItem("cmux.acpmux.rowInsetPx", "1");
    }, flag);
    await page.goto(url());
    await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
    await page.locator(".acpmux-row").first().waitFor();
    expect(await page.locator(".acpmux-spacer[data-row-inset-px]").count()).toBe(flag ? 1 : 0);
    const out: Record<string, number[][]> = {};
    for (const state of STATES) {
      await page.evaluate((s) => {
        const main = document.querySelector<HTMLElement>(".acpmux-main")!;
        const shell = document.querySelector<HTMLElement>(".acpmux-shell")!;
        for (const el of [main, shell]) {
          for (const name of (el.dataset.testAttrs ?? "").split(" ").filter(Boolean)) el.removeAttribute(name);
          for (const name of (el.dataset.testVars ?? "").split(" ").filter(Boolean)) el.style.removeProperty(name);
        }
        for (const [name, value] of Object.entries(s.main ?? {})) main.setAttribute(name, value);
        for (const [name, value] of Object.entries(s.shell ?? {})) shell.setAttribute(name, value);
        for (const [name, value] of Object.entries(s.vars ?? {})) main.style.setProperty(name, value);
        main.dataset.testAttrs = Object.keys(s.main ?? {}).join(" ");
        shell.dataset.testAttrs = Object.keys(s.shell ?? {}).join(" ");
        main.dataset.testVars = Object.keys(s.vars ?? {}).join(" ");
      }, state);
      for (const width of WIDTHS.filter((w) => w >= (state.minWidth ?? 0))) {
        await page.setViewportSize({ width, height: 800 });
        // Two frames on: a width change can put the thread in its flowing placement for a frame (the live
        // drag's), the same in both arms; the boxes compared are the settled ones.
        out[`${state.name} @${width}`] = await page.evaluate(async () => {
          await new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done)));
          return Array.from(document.querySelectorAll<HTMLElement>(".acpmux-thread > .acpmux-row"), (row) => {
            const box = row.getBoundingClientRect();
            return [Math.round(box.left * 64) / 64, Math.round(box.right * 64) / 64];
          });
        });
      }
    }
    return out;
  };

  for (const name of ["chromium", "webkit"] as const)
    describe(name, () => {
      test("rows sit where the calc puts them in every column state and width", async () => {
        const engine = playwright[name];
        const [off, on] = [await boxes(engine, false), await boxes(engine, true)];
        expect(Object.keys(off).length).toBe(
          STATES.reduce((n, s) => n + WIDTHS.filter((w) => w >= (s.minWidth ?? 0)).length, 0),
        );
        for (const key of Object.keys(off)) {
          expect(off[key]!.length, key).toBeGreaterThan(0);
          expect(on[key], key).toEqual(off[key]);
        }
      });
    });
});
