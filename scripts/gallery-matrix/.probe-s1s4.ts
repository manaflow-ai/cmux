import { chromium } from "playwright";
const root = "/tmp/s1s4/gallery";
const server = Bun.serve({ port: 0, fetch(req) { const p = new URL(req.url).pathname; return new Response(Bun.file(root + (p === "/" ? "/index.html" : decodeURIComponent(p)))); } });
const url = new URL(`http://127.0.0.1:${server.port}/frame.html`);
for (const [k, v] of Object.entries({ entry: "agent-pane.composer-hat-header", variant: process.argv[2] ?? "strip-thumb-three", locale: "en", theme: "Apple System Colors", colorScheme: "dark", frame: "component", width: 760, height: 560 })) url.searchParams.set(k, String(v));
const b = await chromium.launch({ channel: "chrome" });
const page = await b.newPage({ viewport: { width: 760, height: 560 } });
await page.goto(url.toString());
await page.waitForSelector("[data-gallery-ready]", { timeout: 30000 }).catch(() => {});
await page.waitForTimeout(1500);
const dump = () => page.evaluate(() => {
  const deck = document.querySelector(".acpmux-hat-deck");
  const marks = [...document.querySelectorAll(".acpmux-hat-deck__mark")].map((m) => { const r = m.getBoundingClientRect(); return `${m.getAttribute("data-deck-key")} x=${r.x.toFixed(0)} w=${r.width.toFixed(0)} peek=${m.hasAttribute("data-peeked")}`; });
  const dr = deck?.getBoundingClientRect();
  return { deck: deck ? `${deck.getAttribute("data-look")} at=${deck.getAttribute("data-at")} x=${dr!.x.toFixed(0)}` : null, marks, head: document.querySelector(".acpmux-running-tray__head")?.textContent?.slice(0, 120) };
});
console.log("rest", JSON.stringify(await dump()));
const m1 = page.locator(".acpmux-hat-deck__mark:nth-child(1)");
if (await m1.count()) { await m1.hover(); await page.waitForTimeout(400); console.log("after1", JSON.stringify(await dump())); }
const m2 = page.locator(".acpmux-hat-deck__mark:nth-child(2)");
if (await m2.count()) {
  const box = await m2.boundingBox(); console.log("m2box", JSON.stringify(box));
  await m2.hover({ force: true }); await page.waitForTimeout(400); console.log("after2", JSON.stringify(await dump()));
  if (box) console.log("at-point", await page.evaluate(([x, y]) => { const e = document.elementFromPoint(x, y); return e?.closest(".acpmux-hat-deck__mark")?.getAttribute("data-deck-key") ?? e?.className; }, [box.x + box.width / 2, box.y + box.height / 2]));
}
await page.screenshot({ path: "/tmp/s1s4probe/after.png" });
await b.close(); server.stop();
