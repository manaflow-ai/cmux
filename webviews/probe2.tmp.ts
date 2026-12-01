import path from "node:path";
import { chromium } from "playwright";
import { galleryFrame } from "./test/support/galleryFrame";
const vite = await (await import("vite")).createServer({ configFile: path.join(import.meta.dir, "vite.config.gallery-dev.ts"), server: { port: 0, host: "127.0.0.1" }, logLevel: "error" });
await vite.listen();
const browser = await chromium.launch({ headless: true });
const base = `http://127.0.0.1:${(vite.httpServer!.address() as any).port}`;
const variants = (process.env.V ?? "").split(",").filter(Boolean).length ? process.env.V!.split(",") : ["box-answered","box-answered-typed","box-superseded","wrap-up-recap-only","box-watching-large","wrap-up-recap-large","box-long-large","box-choices","wrap-up-recap","box-watching"];
const css = process.env.CSS ?? "";
for (const variant of variants) for (const width of [420]) {
  const height = variant.startsWith("box-long") ? 560 : 280;
  const page = await browser.newPage({ viewport: { width, height }, deviceScaleFactor: 2 });
  await page.goto(base + galleryFrame("agent-pane.next-step-card", { variant, width, height, colorScheme: "dark" }));
  await page.waitForFunction(() => document.querySelector("[data-drawn]") !== null, undefined, { timeout: 180000 });
  if (css) { await page.addStyleTag({ content: css }); await page.waitForTimeout(300); }
  const r = await page.evaluate(() => { const f = document.querySelector<HTMLElement>("[data-drawn]")!; const c = f.querySelector(".acpmux-next-step")!; const walk = (e: Element, d: number): string => { if (d > 3) return ""; const cs = getComputedStyle(e); const r = e.getBoundingClientRect(); return `${"  ".repeat(d)}${e.tagName.toLowerCase()}.${(e.className as any).toString().split(" ").join(".")} h=${r.height.toFixed(2)} pad=${cs.paddingTop}/${cs.paddingBottom} m=${cs.marginTop}/${cs.marginBottom} b=${cs.borderTopWidth}/${cs.borderBottomWidth} lh=${cs.lineHeight} fs=${cs.fontSize} gap=${cs.rowGap}\n` + [...e.children].map(k => walk(k, d + 1)).join(""); };
  return walk(c, 0) + `${f.dataset.estimate} ${f.dataset.drawn} chip=${!!c.querySelector(".acpmux-next-step__tag")} controls=${f.querySelectorAll(".acpmux-next-step button:not(.acpmux-next-step__more), .acpmux-next-step input").length} reason=${f.querySelector(".acpmux-next-step__reason")?.textContent ?? ""}`; });
  console.log(variant, width, r);
  await page.close();
}
await browser.close(); await vite.close();
