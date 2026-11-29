import { createServer } from "vite"; import path from "node:path"; import { chromium } from "playwright";
const w = process.argv[2];
const vite = await createServer({ configFile: path.join(w, "vite.config.acpmux-pane.mjs"), server: { port: 0, host: "127.0.0.1" }, logLevel: "error" });
await vite.listen(); const { port } = vite.httpServer.address();
const b = await chromium.launch(); const p = await b.newPage({ viewport: { width: 470, height: 700 } });
await p.goto(`http://127.0.0.1:${port}/?mock`); await p.waitForTimeout(6000);
console.log(await p.evaluate(() => [...document.querySelectorAll(".acpmux-model")].map((e) => e.outerHTML.replace(/<svg.*?<\/svg>/gs, "<svg/>").slice(0, 1500)).join("\n----\n")));
await b.close(); await vite.close();
