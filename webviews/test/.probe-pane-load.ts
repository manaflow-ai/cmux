// Probe (not a test): screenshot the real pane (?mock) while it starts, transparent background shown.
import path from "node:path";
import { chromium } from "playwright";
import { warmViteServer } from "./support/warmDevServer";

const webviews = path.resolve(import.meta.dir, "..");
const tag = process.argv[2] ?? "before";
const { createServer } = await import("vite");
const vite = await createServer({
  configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
  server: { port: 0, host: "127.0.0.1", strictPort: false },
  logLevel: "error",
});
await vite.listen();
await warmViteServer(vite, "/?mock");
const browser = await chromium.launch({ headless: true });
const page = await browser.newPage({ viewport: { width: 566, height: 900 } });
const { port } = vite.httpServer!.address() as { port: number };
const shots: string[] = [];
page.goto(`http://127.0.0.1:${port}/?mock`).catch(() => {});
const t0 = Date.now();
for (let i = 0; i < 30; i++) {
  await page.waitForTimeout(150);
  try {
    const info = await page.evaluate(() => {
      const opaque = (el: Element | null): string[] => {
        const out: string[] = [];
        for (let e = el; e; e = e.parentElement) {
          const s = getComputedStyle(e);
          out.push(`${e.tagName.toLowerCase()}${e.className && typeof e.className === "string" ? "." + e.className.split(" ")[0] : ""}:${s.backgroundColor}${s.backgroundImage !== "none" ? "+img" : ""}`);
        }
        return out;
      };
      const mid = document.elementFromPoint(380, 380);
      const pills = [...document.querySelectorAll<HTMLElement>("button, [role=button]")]
        .filter((b) => /^\s*\d+\s*$/.test(b.textContent ?? "") && b.getBoundingClientRect().height > 0)
        .map((b) => `${b.className}|${b.textContent}|${JSON.stringify(b.getBoundingClientRect())}`);
      return { mid: opaque(mid).slice(0, 8), pills, rows: document.querySelectorAll("[data-row-id], .cv-row").length, active: document.activeElement?.className };
    });
    console.log(Date.now() - t0, JSON.stringify(info));
  } catch (e) {
    console.log(Date.now() - t0, "eval failed", String(e).slice(0, 80));
  }
  if (i % 3 === 0) {
    const file = `/tmp/a018/pane-${tag}-${String(i).padStart(2, "0")}.png`;
    await page.screenshot({ path: file, omitBackground: true }).catch(() => {});
    shots.push(file);
  }
}
console.log(shots.join("\n"));
await browser.close();
await vite.close();
process.exit(0);
