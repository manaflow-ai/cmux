// Probe (not a test): the quiet row's fit step vs the room its items really take, across widths.
import path from "node:path";
import { chromium } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";

const webviews = path.resolve(import.meta.dir, "..");
const { createServer } = await import("vite");
const vite = await createServer({
  configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
  server: { port: 0, host: "127.0.0.1", strictPort: false },
  logLevel: "error",
});
await vite.listen();
const browser = await chromium.launch({ headless: true });
await warmGalleryFrame(vite, "agent-pane.composer-row", { browser, params: { variant: process.argv[2] ?? "claude-auto" } });
const { port } = vite.httpServer!.address() as { port: number };
const page = await browser.newPage({ viewport: { width: 700, height: 300 }, reducedMotion: "reduce" });
await page.goto(`http://127.0.0.1:${port}${galleryFrame("agent-pane.composer-row", { variant: process.argv[2] ?? "claude-auto" })}`);
await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
await page.evaluate(() => (window as any).cmuxAcpmuxComposer?.({ plainFooter: true }));
await page.evaluate(() => document.fonts.ready);
await page.waitForTimeout(500);
for (let w = 560; w >= 300; w -= 4) {
  await page.setViewportSize({ width: w, height: 300 });
  await page.waitForTimeout(80);
  const r = await page.evaluate(() => {
    const bar = document.querySelector<HTMLElement>(".acpmux-composer-foot")!;
    const flat = (el: Element): HTMLElement[] =>
      [...el.children].flatMap((c) => {
        const s = getComputedStyle(c);
        if (s.display === "contents") return flat(c);
        return s.display === "none" || s.position === "absolute" ? [] : [c as HTMLElement];
      });
    const items = flat(bar);
    let border = 0;
    let margins = 0;
    for (const i of items) {
      const s = getComputedStyle(i);
      border += i.getBoundingClientRect().width;
      // auto margins resolve to the free space: count none of them
      const ml = s.marginInlineStart, mr = s.marginInlineEnd;
      margins += (parseFloat(ml) || 0) + (i.classList.contains("acpmux-access") ? 0 : parseFloat(mr) || 0);
    }
    const access = items.find((i) => i.classList.contains("acpmux-access"));
    return {
      cw: bar.clientWidth,
      extra: bar.dataset.fitExtra ?? "0",
      border: Math.round(border),
      margins: Math.round(margins),
      accessMs: access ? getComputedStyle(access).marginInlineStart : "",
      items: items.map((i) => `${i.className.split(" ").slice(0, 2).join(".")}:${Math.round(i.getBoundingClientRect().width)}:${getComputedStyle(i).marginInlineStart}/${getComputedStyle(i).marginInlineEnd}`).join(" "),
      overflow: bar.scrollWidth > bar.clientWidth,
    };
  });
  console.log(w, JSON.stringify(r));
}
await browser.close();
await vite.close();
process.exit(0);
