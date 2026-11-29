// one-off: hold Send pressed per variant of ui.motion-press-scale and screenshot (not committed)
import path from "node:path";
import { chromium } from "playwright";
import { preview } from "vite";
import { waitForFrame } from "./frameReady.mjs";
const root = path.resolve(import.meta.dir, "../..");
const out = process.argv[2];
const server = await preview({ root, configFile: path.join(root, "vite.config.gallery.ts"), preview: { host: "127.0.0.1", port: 0 } });
const base = `http://127.0.0.1:${server.httpServer.address().port}`;
const browser = await chromium.launch();
for (const scheme of ["light", "dark"]) for (const variant of (process.env.V ?? "off,measured,deep").split(",")) {
  const ctx = await browser.newContext({ viewport: { width: 360, height: 120 }, deviceScaleFactor: 3, colorScheme: scheme });
  const page = await ctx.newPage();
  const q = new URLSearchParams({ entry: process.env.E ?? "ui.motion-press-scale", variant, colorScheme: scheme, width: "normal", frame: "component" });
  page.on("pageerror", (e) => console.log("PAGEERR", e.message)); page.on("console", (m) => console.log("CONSOLE", m.type(), m.text().slice(0,200)));
  await page.goto(`${base}/frame.html?${q}`, { waitUntil: "domcontentloaded" });
  await waitForFrame(page, process.env.E ?? "ui.motion-press-scale");
  await page.screenshot({ path: path.join(out, `debug-${variant}-${scheme}.png`) });
  await page.waitForTimeout(3000); const body = await page.evaluate(() => document.body.innerHTML); console.log("BODY", body.slice(0, 1500)); page.on("console", (m) => console.log("CONSOLE", m.text()));
  const send = page.locator("button", { hasText: "Send" }).first();
  const box = await send.boundingBox();
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
  await page.mouse.down();
  await page.waitForTimeout(500);
  const s = await send.evaluate((el) => getComputedStyle(el).scale);
  await page.screenshot({ path: path.join(out, `${variant}-${scheme}.png`) });
  console.log(variant, scheme, "computed scale:", s);
  await page.mouse.up(); await ctx.close();
}
await browser.close(); server.httpServer.close();
