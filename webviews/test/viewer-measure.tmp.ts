// Temporary: measures the video viewer's open/close and records screenshots/video. Not committed.
import path from "node:path";
import { mkdirSync } from "node:fs";
import { chromium, webkit, type BrowserType } from "playwright";
const out = process.env.OUT ?? "/tmp/vv-out";
const label = process.env.LABEL ?? "after";
const shots = process.env.SHOTS === "1";
mkdirSync(out, { recursive: true });
const { createServer } = await import("vite");
const webviews = path.resolve(import.meta.dir, "..");
const vite = await createServer({ root: webviews, configFile: path.join(webviews, "vite.config.ts"), server: { port: 0, host: "127.0.0.1" }, logLevel: "error" });
await vite.listen();
const { port } = vite.httpServer!.address() as { port: number };
const url = `http://127.0.0.1:${port}/test/browser/inline-video-controls.html?width=480`;
const median = (a: number[]) => { const s = [...a].sort((x, y) => x - y); return s[Math.floor(s.length / 2)]; };
const result: Record<string, unknown> = {};
for (const [name, type] of [["chromium", chromium], ["webkit", webkit]] as [string, BrowserType][]) {
  const browser = await type.launch({ headless: true });
  const ctx = await browser.newContext({ viewport: { width: 900, height: 600 }, colorScheme: "dark", ...(shots ? { recordVideo: { dir: out, size: { width: 900, height: 600 } } } : {}) });
  const page = await ctx.newPage();
  await page.goto(url);
  await page.addStyleTag({ content: "html,body{background:#1e1e20;color:#ddd}" });
  await page.locator(".cv-media__expand").waitFor({ state: "attached" });
  await page.waitForTimeout(1500);
  const opens: number[] = [], closes: number[] = [];
  for (let i = 0; i < 20; i++) {
    const o = await page.evaluate(async () => {
      const t0 = performance.now();
      (document.querySelector(".cv-media__expand") as HTMLElement).click();
      while (!document.querySelector(".acpmux-image-viewer .cv-playback")) await new Promise(requestAnimationFrame);
      await new Promise(requestAnimationFrame);
      return performance.now() - t0;
    });
    opens.push(o);
    const c = await page.evaluate(async () => {
      const t0 = performance.now();
      document.activeElement?.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
      while (document.querySelector(".acpmux-image-viewer")) await new Promise(requestAnimationFrame);
      await new Promise(requestAnimationFrame);
      return performance.now() - t0;
    });
    closes.push(c);
  }
  const s = await page.evaluate(() => ({ hasScrub: 0 }));
  await page.locator(".cv-media__expand").click({ force: true });
  await page.locator(".acpmux-image-viewer .cv-playback").waitFor();
  const scrub = page.locator(".acpmux-image-viewer .cv-playback__scrub");
  s.hasScrub = await scrub.count();
  const inlineVisible = await page.evaluate(() => getComputedStyle(document.querySelector(".cv-media > .cv-media__frame")!).visibility);
  result[name] = { openMedianMs: +median(opens).toFixed(1), closeMedianMs: +median(closes).toFixed(1), opens: opens.map((x) => +x.toFixed(1)), closes: closes.map((x) => +x.toFixed(1)), scrubCount: s.hasScrub, inlineFrameVisibility: inlineVisible };
  if (shots && s.hasScrub) {
    await page.waitForTimeout(600);
    await page.screenshot({ path: `${out}/viewer-${name}-paused.png` });
    await page.locator(".acpmux-image-viewer .cv-playback__play").click();
    await page.waitForTimeout(1800);
    await page.screenshot({ path: `${out}/viewer-${name}-playing.png` });
    const box = (await scrub.boundingBox())!;
    await page.mouse.move(box.x + box.width * 0.2, box.y + box.height / 2);
    await page.mouse.down();
    for (let k = 2; k <= 7; k++) { await page.mouse.move(box.x + box.width * k / 10, box.y + box.height / 2); await page.waitForTimeout(120); }
    await page.mouse.up();
    await page.locator(".acpmux-image-viewer .cv-playback__play").click();
    await page.waitForTimeout(300);
    await page.screenshot({ path: `${out}/viewer-${name}-scrubbed.png` });
    const t1 = await page.evaluate(() => (document.querySelector(".acpmux-image-viewer video") as HTMLVideoElement).currentTime);
    await scrub.focus();
    await page.keyboard.press("ArrowRight");
    await page.locator(".acpmux-image-viewer-action").focus();
    await page.keyboard.press("ArrowLeft");
    const t2 = await page.evaluate(() => (document.querySelector(".acpmux-image-viewer video") as HTMLVideoElement).currentTime);
    (result[name] as Record<string, unknown>).seek = { afterDrag: t1, afterKeys: t2 };
    await page.mouse.click(box.x + box.width * 0.1, box.y + box.height / 2);
    await page.waitForTimeout(300);
    (result[name] as Record<string, unknown>).afterClick10pct = await page.evaluate(() => (document.querySelector(".acpmux-image-viewer video") as HTMLVideoElement).currentTime);
    await page.waitForTimeout(500);
    await page.keyboard.press("Escape");
    await page.waitForTimeout(500);
    await page.screenshot({ path: `${out}/viewer-${name}-closed.png` });
  }
  await ctx.close();
  if (shots) { const v = page.video(); if (v) await v.saveAs(`${out}/viewer-${name}.webm`); }
  await browser.close();
}
await Bun.write(`${out}/measure-${label}.json`, JSON.stringify(result, null, 2));
console.log(JSON.stringify(Object.fromEntries(Object.entries(result).map(([k, v]: [string, any]) => [k, { open: v.openMedianMs, close: v.closeMedianMs, scrub: v.scrubCount, inline: v.inlineFrameVisibility, seek: v.seek, click10: v.afterClick10pct }]))));
await vite.close();
process.exit(0);
