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
console.log(JSON.stringify(await page.evaluate(async () => {
  const foot = document.querySelector(".nt-foot .acpmux-composer-foot");
  const mod = await import("/gallery/src/agent-session/acpmux/composerRowFit.ts").catch((e) => ({ err: String(e) }));
  const out = { attrs: [...foot.attributes].map((a) => a.name + "=" + a.value), wrap: foot.closest(".nt-input").hasAttribute("data-row-wrap"), footW: foot.clientWidth, items: [...foot.querySelectorAll(".acpmux-access, .acpmux-model, .acpmux-effort, .acpmux-chips > *")].map((e) => e.className.split(" ")[0] + ":" + Math.round(e.getBoundingClientRect().width)) };
  if (mod.err) out.err = mod.err;
  const input = foot.closest(".nt-input"); const cs = getComputedStyle(input); const nf = document.querySelector(".nt-foot"); const ncs = getComputedStyle(nf);
  out.grid = [cs.gridTemplateColumns, cs.gridTemplateRows, cs.gridTemplateAreas, input.clientWidth];
  out.ntfoot = [Math.round(nf.getBoundingClientRect().left), Math.round(nf.getBoundingClientRect().width), ncs.gridArea, ncs.marginLeft, ncs.marginRight, ncs.width, ncs.maxWidth, ncs.justifySelf];
  return out;
})));
await browser.close();
