import { chromium, webkit } from "playwright";
const out = process.argv[2];
const variants = ["claude-code", "claude-code-typed", "claude-code-running", "standard-beside"];
let browser;
try { browser = await webkit.launch(); } catch (e) {
  browser = await chromium.launch({ channel: process.env.PW_CHANNEL || undefined, executablePath: process.env.PW_EXE || undefined });
}
const page = await browser.newPage({ viewport: { width: 1100, height: 420 }, deviceScaleFactor: 2, colorScheme: "dark" });
for (const v of variants) {
  await page.goto(`http://127.0.0.1:4291/gallery/?entry=agent-pane.composer-claude-code&variant=${v}&colorScheme=dark&width=wide`, { waitUntil: "networkidle", timeout: 120000 });
  await page.waitForTimeout(2500);
  await page.screenshot({ path: `${out}/${v}.png` });
  const info = await page.evaluate(() => {
    const f = document.querySelector(".acpmux-composer");
    return f ? { look: f.getAttribute("data-composer-look"), variant: f.getAttribute("data-composer-variant") } : "no composer in top document";
  });
  console.log(v, JSON.stringify(info));
}
await browser.close();
