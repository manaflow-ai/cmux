import path from "node:path";
import { chromium } from "playwright";
import { galleryFrame } from "./test/support/galleryFrame";
const webviews = import.meta.dir;
const { createServer } = await import("vite");
const vite = await createServer({ configFile: path.join(webviews, "vite.config.gallery-dev.ts"), server: { port: 0, host: "127.0.0.1" }, logLevel: "error" });
await vite.listen();
const browser = await chromium.launch({ headless: true });
const base = `http://127.0.0.1:${(vite.httpServer!.address() as any).port}`;
const variants = (process.env.V ?? "box-answered,wrap-up-recap-only,box-watching-large,box-choices").split(",");
for (const variant of variants) {
  const width = 420; const height = variant.startsWith("box-long") ? 560 : 280;
  const page = await browser.newPage({ viewport: { width, height }, deviceScaleFactor: 2 });
  await page.goto(base + galleryFrame("agent-pane.next-step-card", { variant, width, height, colorScheme: "dark" }));
  await page.waitForFunction(() => document.querySelector("[data-drawn]") !== null, undefined, { timeout: 180000 });
  const r = await page.evaluate(() => {
    const f = document.querySelector<HTMLElement>("[data-drawn]")!;
    const card = f.querySelector<HTMLElement>(".acpmux-next-step")!;
    const kids = [...card.querySelectorAll<HTMLElement>("*")].filter(e => e.parentElement === card || e.parentElement?.parentElement === card).map(e => `${e.className}|${e.getBoundingClientRect().height.toFixed(2)}|${getComputedStyle(e).paddingTop}/${getComputedStyle(e).paddingBottom}/${getComputedStyle(e).marginTop}/${getComputedStyle(e).marginBottom}/${getComputedStyle(e).borderTopWidth}`);
    const cs = getComputedStyle(card);
    const pr = card.querySelector<HTMLElement>(".acpmux-question-answered-prompt");
    const extra = { hair: cs.getPropertyValue("--cmux-hairline"), rootHair: getComputedStyle(document.documentElement).getPropertyValue("--cmux-hairline"), dppx: devicePixelRatio, prompt: pr ? `${pr.innerHTML.slice(0,200)} lh ${getComputedStyle(pr).lineHeight} fs ${getComputedStyle(pr).fontSize} disp ${getComputedStyle(pr).display}` : "", ansLh: (()=>{const a=card.querySelector<HTMLElement>(".acpmux-question-answered-answer"); return a? `${getComputedStyle(a).lineHeight} ${getComputedStyle(a).fontSize}`:""})(), item: (()=>{const a=card.querySelector<HTMLElement>(".acpmux-question-answered-item"); return a? `${getComputedStyle(a).display} gap ${getComputedStyle(a).rowGap}`:""})() };
    const rules: string[] = [];
    for (const sh of [...document.styleSheets]) { let rs: CSSRule[] = []; try { rs = [...sh.cssRules]; } catch {} const walk = (list: CSSRule[]) => { for (const r of list) { if ((r as any).cssRules) walk([...(r as any).cssRules]); const sr = r as CSSStyleRule; if (sr.selectorText && /border/.test(sr.cssText)) { try { if (card.matches(sr.selectorText)) rules.push(sr.cssText.slice(0, 300)); } catch {} } } }; walk(rs); }
    return { rules, extra, est: f.dataset.estimate, drawn: f.dataset.drawn, card: `${card.className} pad ${cs.paddingTop}/${cs.paddingBottom} border ${cs.borderTopWidth}/${cs.borderBottomWidth} gap ${cs.rowGap} display ${cs.display}`, kids };
  });
  console.log(variant, JSON.stringify(r, null, 1));
  await page.close();
}
await browser.close(); await vite.close();
