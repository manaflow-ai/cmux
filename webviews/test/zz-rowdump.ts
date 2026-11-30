// Scratch: row boxes of three gallery states, to compare two trees. Not part of the PR.
import path from "node:path";
import { writeFileSync } from "node:fs";
import { chromium } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
const { createServer } = await import("vite");
const webviews = path.resolve(import.meta.dir, "..");
const vite = await createServer({
  configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
  server: { port: 0, host: "127.0.0.1", strictPort: false },
  logLevel: "error",
});
await vite.listen();
const browser = await chromium.launch({ headless: true });
const spacing = (process.env.LOOKS ?? "shipped").split(",");
const states: [string, string[]][] = [
  ["agent-pane.chat-live-gap", ["before", "jumps", "slot8", "shipped"].flatMap((l) => [`${l}-run`, `${l}-reply`])],
  ["agent-pane.prompt-after-tool-rows", ["centered"]],
  ["agent-pane.chat-row-spacing", spacing.flatMap((l) => [`closed-${l}`, `open-${l}`])],
];
const out: Record<string, unknown> = {};
const port = (vite.httpServer!.address() as { port: number }).port;
for (const [entry, variants] of states) {
  await warmGalleryFrame(vite, entry, { browser, params: { variant: variants[0] } });
  for (const variant of variants)
    for (const width of [760, 520]) {
      const page = await browser.newPage({ viewport: { width, height: 900 } });
      try {
        await page.goto(`http://127.0.0.1:${port}${galleryFrame(entry, { variant, colorScheme: "light" })}`, { waitUntil: "load" });
        await page.waitForSelector("[data-row-id]");
        if (variant.startsWith("open-")) {
          const head = page.locator(".acpmux-messageRun button").first();
          await page.waitForTimeout(1500);
          if ((await head.getAttribute("aria-expanded")) !== "true") await head.click();
          await page.waitForSelector(".acpmux-messageRun button[aria-expanded=true]");
        }
        await page.evaluate(() => document.fonts.ready.then(() => undefined));
        const boxes = () =>
          page.evaluate(() =>
            [...document.querySelectorAll("[data-row-id]")].map((e) => {
              const b = e.getBoundingClientRect();
              const r = (n: number) => Math.round(n * 2) / 2;
              return `${e.getAttribute("data-row-id")} top=${r(b.top)} h=${r(b.height)}`;
            }),
          );
        let last = "";
        let still = 0;
        for (let i = 0; i < 400 && still < 15; i += 1) {
          await page.waitForTimeout(50);
          const now = (await boxes()).join("|");
          still = now === last ? still + 1 : 0;
          last = now;
        }
        const first = await boxes();
        // A resize and back: the settle path, with the carry on the changed tree.
        await page.setViewportSize({ width: width - 137, height: 900 });
        await page.waitForTimeout(1200);
        const narrow = await boxes();
        await page.setViewportSize({ width, height: 900 });
        await page.waitForTimeout(1200);
        const back = await boxes();
        out[`${entry} ${variant} ${width}`] = { first, narrow, back };
      } catch (error) {
        out[`${entry} ${variant} ${width}`] = String(error).split("\n")[0];
      } finally {
        await page.close();
      }
    }
}
writeFileSync(process.env.OUT!, JSON.stringify(out, null, 1));
await browser.close();
await vite.close();
process.exit(0);
