import { chromium } from "playwright";
const browser = await chromium.launch({ headless: true });
const page = await (await browser.newContext({ viewport: { width: 320, height: 640 }, colorScheme: "dark" })).newPage();
const q = new URLSearchParams({ entry: "agent-pane.new-tab", entryPath: "src/agent-session/acpmux/newtab/NewTabScreen.gallery.ts", variant: "reasoning-chip", colorScheme: "dark", frame: "component" });
await page.goto("http://127.0.0.1:5791/gallery/frame.html?" + q);
for (;;) { try { await page.waitForFunction(() => document.documentElement.dataset.galleryReady, undefined, { timeout: 60000 }); break; } catch (e) { if (!/context was destroyed|navigat/i.test(String(e))) throw e; } }
await page.evaluate(() => { const r = document.documentElement.style; for (const k of ["composer-zoom","density-scale","density-text-scale"]) r.setProperty("--cmux-"+k,"1.5"); r.setProperty("--cmux-interface-scale","1.5"); r.setProperty("--cmux-row-text-scale","1.5"); window.dispatchEvent(new Event("cmux-ui-scale-change")); });
await page.waitForTimeout(400);
console.log(await page.evaluate(() => { const out=[]; for (let e=document.querySelector(".nt-foot"); e; e=e.parentElement) { const z=getComputedStyle(e).zoom; if (z!=="1") out.push(e.className.toString().slice(0,60)+" zoom="+z); } return out.join(" | ") || "no zoom"; }));
await browser.close();
