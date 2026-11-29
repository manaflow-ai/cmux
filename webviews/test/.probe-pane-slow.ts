// Probe (not a test): the real pane (?mock) with _acpmux/attach held, so the chat opens before its rows.
import path from "node:path";
import { chromium } from "playwright";
import { warmViteServer } from "./support/warmDevServer";
const webviews = path.resolve(import.meta.dir, "..");
const tag = process.argv[2] ?? "before";
const { createServer } = await import("vite");
const vite = await createServer({ configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"), server: { port: 0, host: "127.0.0.1", strictPort: false }, logLevel: "error" });
await vite.listen();
await warmViteServer(vite, "/?mock");
const browser = await chromium.launch({ headless: true });
const page = await browser.newPage({ viewport: { width: 566, height: 900 }, colorScheme: "dark" });
await page.addInitScript(() => { (globalThis as any).cmuxAcpmuxMockSlowMethod = "_acpmux/attach"; (globalThis as any).cmuxAcpmuxMockSlowMs = 8000; });
const { port } = vite.httpServer!.address() as { port: number };
page.goto(`http://127.0.0.1:${port}/?mock`).catch(() => {});
const t0 = Date.now();
for (let i = 0; i < 40; i++) {
  await page.waitForTimeout(250);
  const info = await page.evaluate(() => {
    const out: any = { rows: document.querySelectorAll(".cv-row,[data-row-id]").length };
    out.loading = !!document.querySelector(".acpmux-transcript-loading");
    out.spinner = document.querySelector(".acpmux-transcript-loading")?.innerHTML.slice(0, 60);
    out.pull = document.querySelector(".acpmux-tray-pull")?.textContent;
    out.active = (document.activeElement as HTMLElement)?.className?.slice?.(0, 60);
    const sel = getSelection(); out.sel = sel?.anchorNode ? (sel.anchorNode as any).parentElement?.className?.slice?.(0,60) ?? sel.anchorNode.nodeName : null;
    out.composer = !!document.querySelector(".acpmux-composer");
    return out;
  }).catch((e) => String(e).slice(0, 60));
  console.log(Date.now() - t0, JSON.stringify(info));
  if (i % 4 === 0) await page.screenshot({ path: `/tmp/a018/pane-slow-${tag}-${String(i).padStart(2, "0")}.png` }).catch(() => {});
}
await browser.close(); await vite.close(); process.exit(0);
