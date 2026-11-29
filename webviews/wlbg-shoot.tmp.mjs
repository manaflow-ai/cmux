import { chromium } from "playwright";
import { createServer } from "node:http";
import { readFile } from "node:fs/promises";
import { extname, join } from "node:path";
const types = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".json": "application/json", ".svg": "image/svg+xml", ".woff2": "font/woff2", ".png": "image/png", ".wasm": "application/wasm" };
const cases = JSON.parse(await readFile("/tmp/wlbg-m2.json", "utf8"));
const browser = await chromium.launch({ executablePath: "/usr/bin/google-chrome", args: ["--font-render-hinting=none", "--disable-gpu"] });
for (const side of ["base", "head"]) {
  const root = `/tmp/wlbg-gal-${side}`;
  const server = createServer(async (req, res) => {
    const p = decodeURIComponent(new URL(req.url, "http://x").pathname);
    try { const b = await readFile(join(root, p === "/" ? "index.html" : p)); res.writeHead(200, { "content-type": types[extname(p)] ?? "application/octet-stream" }); res.end(b); }
    catch { res.writeHead(404); res.end(); }
  }).listen(0);
  await new Promise((r) => server.once("listening", r));
  const port = server.address().port;
  for (const c of cases) {
    const page = await browser.newPage({ viewport: { width: c.params.width, height: c.params.height }, deviceScaleFactor: 2 });
    const q = new URLSearchParams(Object.entries({...c.params, reducedMotion:"true"}).map(([k, v]) => [k, String(v)]));
    page.on("pageerror",(e)=>console.log("ERR",c.id,String(e).slice(0,200)));
    await page.goto(`http://127.0.0.1:${port}/${c.path_or_url}?${q}`, { waitUntil: "networkidle" });
    await page.waitForSelector('[data-gallery-ready="1"]', { timeout: 30000 }).catch(()=>console.log("NOTREADY",side,c.id));
    await page.evaluate(() => document.fonts.ready);
    await page.waitForTimeout(400);
    await page.screenshot({ path: `/tmp/wlbg-shots/${side}/${c.id}.png`, animations: "disabled" });
    await page.close();
  }
  server.close();
}
await browser.close();
