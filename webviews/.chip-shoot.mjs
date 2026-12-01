// Captures gallery frames of the machine chip and measures overlaps. Usage: node shoot.mjs OUT BASE JOBS.json
import { chromium } from "playwright";
import fs from "node:fs";
const [out, base, jobsFile] = process.argv.slice(2);
const jobs = JSON.parse(fs.readFileSync(jobsFile, "utf8"));
fs.mkdirSync(out, { recursive: true });
const browser = await chromium.launch({ executablePath: "/usr/bin/google-chrome", args: ["--no-sandbox"] });
const report = [];
for (const job of jobs) {
  const page = await browser.newPage({ viewport: { width: job.width, height: job.height ?? 520 }, deviceScaleFactor: 2 });
  const errors = [];
  page.on("pageerror", (e) => errors.push(String(e).slice(0, 200)));
  try {
    await page.goto(base + job.url, { waitUntil: "load", timeout: 60000 });
    await page.waitForTimeout(job.wait ?? 2500);
    if (job.dir) await page.evaluate((dir) => (document.documentElement.dir = dir), job.dir);
    if (job.eval) await page.evaluate(job.eval).then((v) => errors.push("EVAL " + JSON.stringify(v))).catch((e) => errors.push("eval " + String(e).slice(0, 200)));
    if (job.hover) await page.hover(job.hover, { timeout: 4000 }).catch((e) => errors.push("hover " + String(e).slice(0, 120)));
    if (job.click) await page.click(job.click, { timeout: 4000 }).catch((e) => errors.push("click " + String(e).slice(0, 120)));
    if (job.dir || job.eval || job.hover || job.click) await page.waitForTimeout(700);
    const measure = await page.evaluate(() => {
      const box = (el) => { const r = el.getBoundingClientRect(); return { l: Math.round(r.left), r: Math.round(r.right), t: Math.round(r.top), b: Math.round(r.bottom), w: Math.round(r.width) }; };
      const slot = document.querySelector(".acpmux-machine-chip-slot") ?? document.querySelector(".acpmux-machine-chip");
      if (!slot) return { chip: null };
      const chip = box(slot);
      const foot = slot.closest(".acpmux-composer-foot") ?? slot.parentElement;
      const hits = [];
      for (const el of foot.querySelectorAll("button, [role=button], .acpmux-context-ring, .acpmux-picker-button")) {
        if (slot.contains(el)) continue;
        const style = getComputedStyle(el);
        if (style.display === "none" || style.visibility === "hidden" || Number(style.opacity) === 0) continue;
        const b = box(el);
        if (b.w === 0) continue;
        if (b.l < chip.r && b.r > chip.l && b.t < chip.b && b.b > chip.t) hits.push({ what: (el.getAttribute("aria-label") || el.className || el.tagName).toString().slice(0, 60), ...b });
      }
      const name = document.querySelector(".acpmux-machine-chip-name");
      const state = document.querySelector(".acpmux-machine-chip-state");
      const popups = [...document.querySelectorAll(".ui-popup")].map((p) => { const b = box(p); return { ...b, clipped: b.l < 0 || b.t < 0 || b.r > innerWidth || b.b > innerHeight, scrolls: p.scrollHeight > p.clientHeight + 1 || [...p.querySelectorAll("*")].some((c) => c.scrollHeight > c.clientHeight + 1 && getComputedStyle(c).overflowY !== "visible") }; });
      return { chip, foot: box(foot), hits, name: name ? { shown: getComputedStyle(name).display !== "none", cut: name.scrollWidth > name.clientWidth, w: Math.round(name.getBoundingClientRect().width) } : null, state: state ? getComputedStyle(state).display !== "none" : null, popups, vw: innerWidth };
    });
    await page.screenshot({ path: `${out}/${job.name}.png` });
    report.push({ name: job.name, ...measure, errors });
  } catch (e) {
    report.push({ name: job.name, failed: String(e).slice(0, 300), errors });
  }
  await page.close();
}
await browser.close();
fs.writeFileSync(`${out}/report.json`, JSON.stringify(report, null, 1));
for (const r of report) console.log(JSON.stringify(r));
