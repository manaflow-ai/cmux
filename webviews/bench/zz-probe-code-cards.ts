import path from "node:path";
import { chromium } from "playwright";
import { servePane } from "/mnt/lane-data/checkouts/cmux/lane--chat-scroll-cache-root/webviews/bench/composer-arms";
const webviews = "/mnt/lane-data/checkouts/cmux/lane--chat-scroll-cache-root/webviews";
const releases: (() => unknown)[] = [];
try {
  const port = await servePane(webviews, { unminified: true }, releases);
  const browser = await chromium.launch({ headless: true }); releases.push(() => browser.close());
  const page = await (await browser.newContext({ viewport: { width: 1200, height: 800 } })).newPage();
  page.on("pageerror", (e) => console.error("pageerror", e.message));
  page.on("console", (m) => { if (m.type() === "error" || m.type() === "warning") console.log("console", m.text().slice(0, 200)); });
  await page.goto(`http://127.0.0.1:${port}/?mock`);
  await page.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, { timeout: 60000 });
  await page.evaluate(() => (window as any).cmuxAcpmuxDebug.loadSeed(40, {}));
  await page.locator(".acpmux-row").first().waitFor();
  await page.waitForTimeout(3000);
  console.log(JSON.stringify(await page.evaluate(() => [...document.querySelectorAll(".cv-codeblock")].slice(-4).map((c) => ({
    cls: c.className, html: c.outerHTML.slice(0, 300), hosts: c.querySelectorAll("diffs-container").length,
    shadowLines: [...c.querySelectorAll("diffs-container")].map((h) => h.shadowRoot?.querySelectorAll("[data-line]").length ?? -1),
  }))), null, 1));
} finally { for (const r of releases.reverse()) await r(); }
