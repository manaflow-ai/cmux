import { test, setDefaultTimeout } from "bun:test";
import path from "node:path";
import { mkdirSync } from "node:fs";
import { chromium } from "playwright";
import { galleryFrame, warmGalleryFrame } from "../test/support/galleryFrame";
setDefaultTimeout(900_000);
const ENTRY = "agent-pane.notice-placement";
const OUT = process.env.NP_OUT!;
const VARIANTS = [
  "today-running",
  "today-ended",
  "hat-running",
  "hat-ended",
  "quiet-running",
  "quiet-ended",
  "quiet-ended-opened",
];
test("capture", async () => {
  mkdirSync(OUT, { recursive: true });
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  const vite = await createServer({
    configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
    server: { port: 0, host: "127.0.0.1", strictPort: false },
    logLevel: "error",
  });
  await vite.listen();
  const browser = await chromium.launch({ headless: true });
  await warmGalleryFrame(vite, ENTRY, { browser, params: { variant: "today-running" } });
  const port = (vite.httpServer!.address() as { port: number }).port;
  const looks: [string, Record<string, string>][] = [
    ["light", { colorScheme: "light" }],
    ["dark", { colorScheme: "dark" }],
    ["glass", { colorScheme: "dark", background: "busy" }],
  ];
  const errors: string[] = [];
  for (const [look, params] of looks)
    for (const variant of VARIANTS) {
      const context = await browser.newContext({ viewport: { width: 800, height: 600 }, deviceScaleFactor: 2 });
      const page = await context.newPage();
      page.on("pageerror", (e) => errors.push(`${variant}/${look}: ${e.message}`));
      await page.goto(`http://127.0.0.1:${port}${galleryFrame(ENTRY, { variant, width: 760, ...params })}`);
      await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1", undefined, {
        timeout: 120_000,
      });
      await page.evaluate(() => document.fonts.ready);
      await page.waitForTimeout(1500);
      await page.screenshot({ path: path.join(OUT, `${variant}-${look}.png`) });
      await context.close();
    }
  console.log("PAGE ERRORS", errors.length, errors.slice(0, 10).join("\n"));
  await browser.close();
  await vite.close();
});
