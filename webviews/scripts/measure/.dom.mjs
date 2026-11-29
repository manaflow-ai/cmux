import { createServer } from "vite"; import path from "node:path"; import { chromium } from "playwright";
const w = process.argv[2];
const vite = await createServer({ configFile: path.join(w, "vite.config.acpmux-pane.mjs"), server: { port: 0, host: "127.0.0.1" }, logLevel: "error" });
await vite.listen(); const { port } = vite.httpServer.address();
const b = await chromium.launch(); const p = await b.newPage({ viewport: { width: 470, height: 700 } });
await p.goto(`http://127.0.0.1:${port}/?mock`); await p.waitForSelector("[data-fit-part=model], .acpmux-model-name", { timeout: 90000 }); await p.waitForTimeout(1500);
console.log(await p.evaluate(() => ({ n: document.querySelectorAll("[data-fit-part]").length, foot: (document.querySelector(".acpmux-model-name")?.closest("button")?.outerHTML ?? "NOBAR").replace(/<svg.*?<\/svg>/gs, "").slice(0, 3000), body: document.body.innerText.slice(0, 400) })));
await b.close(); await vite.close();
