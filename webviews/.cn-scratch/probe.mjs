import { chromium } from "playwright";
const [width, scale] = [Number(process.argv[2]), Number(process.argv[3])];
const browser = await chromium.launch({ headless: true });
const page = await (await browser.newContext({ viewport: { width, height: 640 }, colorScheme: "dark" })).newPage();
const q = new URLSearchParams({ entry: "agent-pane.new-tab", entryPath: "src/agent-session/acpmux/newtab/NewTabScreen.gallery.ts", variant: process.env.V ?? "reasoning-chip", colorScheme: "dark", frame: "component" });
await page.goto(`http://127.0.0.1:5791/gallery/frame.html?${q}`);
for (;;) { try { await page.waitForFunction(() => document.documentElement.dataset.galleryReady, undefined, { timeout: 60000 }); break; } catch (e) { if (!/context was destroyed|navigat/i.test(String(e))) throw e; } }
await page.evaluate((scale) => {
  const r = document.documentElement.style;
  for (const key of ["composer-zoom", "density-scale", "density-text-scale"]) r.setProperty("--cmux-" + key, String(scale));
  r.setProperty("--cmux-interface-scale", String(Math.max(1, scale)));
  r.setProperty("--cmux-row-text-scale", String(scale));
  window.dispatchEvent(new Event("cmux-ui-scale-change"));
}, scale);
await page.waitForTimeout(400);
console.log(JSON.stringify(await page.evaluate(() => {
  const out = {};
  const b = (s) => { const e = document.querySelector(s); if (!e) return null; const r = e.getBoundingClientRect(); const cs = getComputedStyle(e); return [Math.round(r.left), Math.round(r.right), "ml=" + cs.marginLeft, "mr=" + cs.marginRight, "zoom=" + cs.zoom]; };
  for (const s of [".nt-box", ".nt-input", ".nt-split-plus", ".nt-foot", ".nt-foot .acpmux-composer-foot", ".nt-foot .acpmux-access", ".nt-foot .acpmux-access-trigger", ".nt-foot .acpmux-model", ".nt-pickers", ".nt-pickers .acpmux-mic", ".nt-pickers .acpmux-send"]) out[s] = b(s);
  const foot = document.querySelector(".nt-foot .acpmux-composer-foot");
  out.fitAttrs = foot ? [...foot.attributes].filter((a) => a.name.startsWith("data-fit")).map((a) => a.name + "=" + a.value) : null;
  const cs = getComputedStyle(document.querySelector(".nt-foot .acpmux-access") ?? document.body);
  out.accessVars = ["--acpmux-composer-inset", "--acpmux-composer-control", "--acpmux-row-inset", "--acpmux-shield-box"].map((v) => v + "=" + cs.getPropertyValue(v));
  return out;
}), null, 1));
await browser.close();
